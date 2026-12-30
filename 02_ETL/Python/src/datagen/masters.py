"""Deterministic master-data generation and loader for core + logistics reference tables."""

from __future__ import annotations

from dataclasses import dataclass
from decimal import Decimal
import pyodbc

from .config import DatagenProfile
from .rng import EntityRngFactory, make_code, q_unit_money

_SL_LOCATIONS: list[tuple[str, str]] = [
    ("Colombo", "Western"),
    ("Gampaha", "Western"),
    ("Kalutara", "Western"),
    ("Kandy", "Central"),
    ("Matale", "Central"),
    ("Galle", "Southern"),
    ("Matara", "Southern"),
    ("Kurunegala", "North Western"),
    ("Anuradhapura", "North Central"),
    ("Jaffna", "Northern"),
]
_CUSTOMER_TYPES = ("Restaurant", "Hotel", "Retail", "Institution")
_UOMS = ("KG", "CASE", "PACK", "LITRE", "UNIT")
_CARRIER_TYPES = ("InternalFleet", "ThirdParty")
_VEHICLE_TYPES = ("Refrigerated", "Frozen", "Dry", "MultiTemp")


@dataclass(frozen=True)
class MasterDataset:
    centres: list[tuple]
    suppliers: list[tuple]
    categories: list[tuple]  # (code, name, parent_code_or_none)
    products: list[tuple]    # (code, name, cat_code, sup_code, uom, cost, price, is_perishable)
    customers: list[tuple]   # (code, name, type, email, phone, city, province, dc_code)
    carriers: list[tuple]    # (code, name, carrier_type)
    vehicles: list[tuple]    # (code, carrier_code, dc_code, vehicle_type, max_payload_kg)


def generate_masters(profile: DatagenProfile, run_id: str) -> MasterDataset:
    """Generate deterministic master records with zero database access."""
    factory = EntityRngFactory(profile.seed)

    # Distribution centres
    rng_dc = factory.numpy_rng("DistributionCentre")
    centres = []
    dc_codes = []
    for i in range(1, profile.distribution_centres + 1):
        code = make_code(run_id, "DC", i, width=3, max_len=20)
        city, prov = _SL_LOCATIONS[(i - 1) % len(_SL_LOCATIONS)]
        centres.append((code, f"{city} Distribution Centre {i}", city, prov, "Sri Lanka"))
        dc_codes.append(code)

    # Suppliers
    fake_sup = factory.faker("Supplier")
    suppliers = []
    sup_codes = []
    for i in range(1, profile.suppliers + 1):
        code = make_code(run_id, "SUP", i, width=4, max_len=30)
        suppliers.append(
            (
                code,
                fake_sup.company()[:200],
                fake_sup.company_email()[:255],
                fake_sup.numerify("+94-11-###-####")[:30],
                "Sri Lanka",
            )
        )
        sup_codes.append(code)

    # Product categories (first ~20% roots, rest children)
    cat_count = profile.product_categories
    root_count = max(1, cat_count // 4)
    categories = []
    cat_codes = []
    root_codes = []
    for i in range(1, cat_count + 1):
        code = make_code(run_id, "CAT", i, width=3, max_len=30)
        parent = None if i <= root_count else root_codes[(i - root_count - 1) % len(root_codes)]
        categories.append((code, f"Foodservice Category {i}", parent))
        cat_codes.append(code)
        if parent is None:
            root_codes.append(code)

    # Products
    rng_p = factory.numpy_rng("Product")
    fake_p = factory.faker("Product")
    products = []
    for i in range(1, profile.products + 1):
        code = make_code(run_id, "PRD", i, width=5, max_len=30)
        cat_code = cat_codes[int(rng_p.integers(0, len(cat_codes)))]
        sup_code = sup_codes[int(rng_p.integers(0, len(sup_codes)))]
        uom = _UOMS[int(rng_p.integers(0, len(_UOMS)))]
        cost = q_unit_money(float(rng_p.uniform(50.0, 2500.0)))
        margin = Decimal(str(round(float(rng_p.uniform(1.15, 1.45)), 2)))
        price = q_unit_money(cost * margin)
        is_perishable = int(rng_p.random() < 0.45)
        products.append(
            (
                code,
                f"{fake_p.word().title()} {uom} Item {i}"[:200],
                cat_code,
                sup_code,
                uom,
                cost,
                price,
                is_perishable,
            )
        )

    # Customers
    rng_c = factory.numpy_rng("Customer")
    fake_c = factory.faker("Customer")
    customers = []
    for i in range(1, profile.customers + 1):
        code = make_code(run_id, "CUS", i, width=5, max_len=30)
        dc_idx = int(rng_c.integers(0, len(dc_codes)))
        city, prov = _SL_LOCATIONS[dc_idx % len(_SL_LOCATIONS)]
        ctype = _CUSTOMER_TYPES[int(rng_c.choice(len(_CUSTOMER_TYPES), p=[0.45, 0.25, 0.20, 0.10]))]
        customers.append(
            (
                code,
                fake_c.company()[:200],
                ctype,
                fake_c.company_email()[:255],
                fake_c.numerify("+94-77-###-####")[:30],
                city,
                prov,
                dc_codes[dc_idx],
            )
        )

    # Carriers & Vehicles
    rng_l = factory.numpy_rng("LogisticsMaster")
    carriers = []
    car_codes = []
    for i in range(1, profile.carriers + 1):
        code = make_code(run_id, "CAR", i, width=3, max_len=30)
        ctype = _CARRIER_TYPES[0 if i == 1 else int(rng_l.integers(0, len(_CARRIER_TYPES)))]
        carriers.append((code, f"GlobalFood Carrier {i}", ctype))
        car_codes.append(code)

    vehicles = []
    for i in range(1, profile.vehicles + 1):
        code = make_code(run_id, "VEH", i, width=4, max_len=30)
        car_code = car_codes[(i - 1) % len(car_codes)]
        dc_code = dc_codes[(i - 1) % len(dc_codes)]
        vtype = _VEHICLE_TYPES[int(rng_l.integers(0, len(_VEHICLE_TYPES)))]
        payload = q_unit_money(float(rng_l.uniform(1200.0, 8000.0)))
        vehicles.append((code, car_code, dc_code, vtype, payload))

    return MasterDataset(
        centres=centres,
        suppliers=suppliers,
        categories=categories,
        products=products,
        customers=customers,
        carriers=carriers,
        vehicles=vehicles,
    )


def load_masters(conn: pyodbc.Connection, ds: MasterDataset) -> dict[str, dict[str, int]]:
    """Insert master records in FK order inside a transaction and return code->ID maps."""
    cur = conn.cursor()
    cur.fast_executemany = False

    def _map(sql: str, codes: list[str]) -> dict[str, int]:
        ph = ",".join("?" * len(codes))
        cur.execute(sql.format(ph=ph), *codes)
        return {str(r[0]): int(r[1]) for r in cur.fetchall()}

    # 1. DistributionCentre
    cur.executemany(
        """INSERT INTO core.DistributionCentre (CentreCode, CentreName, City, Province, Country)
           VALUES (?, ?, ?, ?, ?);""",
        ds.centres,
    )
    dc_map = _map("SELECT CentreCode, DistributionCentreID FROM core.DistributionCentre WHERE CentreCode IN ({ph});", [r[0] for r in ds.centres])

    # 2. Supplier
    cur.executemany(
        """INSERT INTO core.Supplier (SupplierCode, SupplierName, ContactEmail, Phone, Country)
           VALUES (?, ?, ?, ?, ?);""",
        ds.suppliers,
    )
    sup_map = _map("SELECT SupplierCode, SupplierID FROM core.Supplier WHERE SupplierCode IN ({ph});", [r[0] for r in ds.suppliers])

    # 3. ProductCategory (roots then children)
    roots = [(c, n, None) for c, n, p in ds.categories if p is None]
    cur.executemany(
        "INSERT INTO core.ProductCategory (CategoryCode, CategoryName, ParentCategoryID) VALUES (?, ?, ?);",
        roots,
    )
    cat_map = _map("SELECT CategoryCode, ProductCategoryID FROM core.ProductCategory WHERE CategoryCode IN ({ph});", [r[0] for r in roots])
    children = [(c, n, cat_map[p]) for c, n, p in ds.categories if p is not None]
    if children:
        cur.executemany(
            "INSERT INTO core.ProductCategory (CategoryCode, CategoryName, ParentCategoryID) VALUES (?, ?, ?);",
            children,
        )
        cat_map.update(_map("SELECT CategoryCode, ProductCategoryID FROM core.ProductCategory WHERE CategoryCode IN ({ph});", [r[0] for r in children]))

    # 4. Product
    prod_rows = [(c, n, cat_map[cc], sup_map[sc], uom, cost, price, per) for c, n, cc, sc, uom, cost, price, per in ds.products]
    cur.executemany(
        """INSERT INTO core.Product (ProductCode, ProductName, ProductCategoryID, PrimarySupplierID,
                                     UnitOfMeasure, UnitCost, UnitPrice, IsPerishable)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?);""",
        prod_rows,
    )
    prod_map = _map("SELECT ProductCode, ProductID FROM core.Product WHERE ProductCode IN ({ph});", [r[0] for r in ds.products])

    # 5. Customer
    cust_rows = [(c, n, t, e, ph, ci, pr, dc_map[dc]) for c, n, t, e, ph, ci, pr, dc in ds.customers]
    cur.executemany(
        """INSERT INTO core.Customer (CustomerCode, CustomerName, CustomerType, Email, Phone, City, Province, DistributionCentreID)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?);""",
        cust_rows,
    )
    cust_map = _map("SELECT CustomerCode, CustomerID FROM core.Customer WHERE CustomerCode IN ({ph});", [r[0] for r in ds.customers])

    # 6. Carrier
    cur.executemany(
        "INSERT INTO logistics.Carrier (CarrierCode, CarrierName, CarrierType) VALUES (?, ?, ?);",
        ds.carriers,
    )
    car_map = _map("SELECT CarrierCode, CarrierID FROM logistics.Carrier WHERE CarrierCode IN ({ph});", [r[0] for r in ds.carriers])

    # 7. Vehicle
    veh_rows = [(c, car_map[cc], dc_map[dc], vt, pl) for c, cc, dc, vt, pl in ds.vehicles]
    cur.executemany(
        """INSERT INTO logistics.Vehicle (VehicleCode, CarrierID, DistributionCentreID, VehicleType, MaxPayloadKg)
           VALUES (?, ?, ?, ?, ?);""",
        veh_rows,
    )
    veh_map = _map("SELECT VehicleCode, VehicleID FROM logistics.Vehicle WHERE VehicleCode IN ({ph});", [r[0] for r in ds.vehicles])

    conn.commit()
    return {
        "dc": dc_map,
        "supplier": sup_map,
        "category": cat_map,
        "product": prod_map,
        "customer": cust_map,
        "carrier": car_map,
        "vehicle": veh_map,
    }
