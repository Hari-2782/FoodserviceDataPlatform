"""Real two-session concurrency tests for logistics.usp_DispatchDelivery.

Target: DE_FOOD_SOURCE_DEV ONLY (never touches DE_FOOD_SOURCE).
Tests:
  A. Simultaneous dispatches competing for the SAME SalesOrderLine (ordered=10; D1=7, D2=7).
     Expected: exactly 1 succeeds (Dispatched), exactly 1 fails with 52012.
  B. Simultaneous dispatches competing for the SAME InventoryLot (OnHand=10, Reserved=2 -> Avail=8; D3=6, D4=6).
     Expected: exactly 1 succeeds (Dispatched, OnHand=4, Reserved=2), exactly 1 fails with 52015.

Uses uniquely prefixed CC-<hex> rows and cleans up only those rows in a finally block.
"""
import threading
import uuid
import pyodbc

CONN_STR = (
    "DRIVER={ODBC Driver 18 for SQL Server};"
    "SERVER=localhost\\DEPROJECT;"
    "DATABASE=DE_FOOD_SOURCE_DEV;"
    "Trusted_Connection=yes;"
    "Encrypt=yes;"
    "TrustServerCertificate=yes;"
)


def connect():
    conn = pyodbc.connect(CONN_STR, autocommit=True, timeout=15)
    cur = conn.cursor()
    cur.execute("SET ANSI_NULLS ON; SET QUOTED_IDENTIFIER ON;")
    cur.execute("SELECT DB_NAME();")
    db = cur.fetchone()[0]
    if db != "DE_FOOD_SOURCE_DEV":
        conn.close()
        raise RuntimeError(f"SAFETY ABORT: connected to {db}, expected DE_FOOD_SOURCE_DEV")
    return conn


def dispatch_worker(delivery_id, barrier, results, idx):
    conn = connect()
    try:
        cur = conn.cursor()
        barrier.wait(timeout=10)
        cur.execute("EXEC logistics.usp_DispatchDelivery @DeliveryID = ?, @DispatchedBy = N'cc_test';", delivery_id)
        row = cur.fetchone()
        results[idx] = ("OK", row[1] if row else "OK")
    except Exception as exc:
        results[idx] = ("ERR", str(exc))
    finally:
        conn.close()


def main():
    tag = uuid.uuid4().hex[:8].upper()
    conn = connect()
    cur = conn.cursor()

    def table_counts():
        cur.execute("""
            SELECT s.name + '.' + t.name,
                   (SELECT ISNULL(SUM(p.rows), 0) FROM sys.partitions p WHERE p.object_id = t.object_id AND p.index_id IN (0,1))
            FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id
            WHERE s.name IN ('core','sales','procurement','inventory','logistics')
            ORDER BY 1;
        """)
        return dict(cur.fetchall())

    pre_counts = table_counts()
    ids = {}
    try:
        # Setup isolated rows
        cur.execute("INSERT INTO core.DistributionCentre (CentreCode,CentreName,City,Province) OUTPUT INSERTED.DistributionCentreID VALUES (?,?, 'Colombo','Western');", f"CC-{tag}", f"CC DC {tag}")
        ids["dc"] = cur.fetchone()[0]
        cur.execute("INSERT INTO core.Supplier (SupplierCode,SupplierName) OUTPUT INSERTED.SupplierID VALUES (?,?);", f"CC-{tag}", f"CC Sup {tag}")
        ids["sup"] = cur.fetchone()[0]
        cur.execute("INSERT INTO core.ProductCategory (CategoryCode,CategoryName) OUTPUT INSERTED.ProductCategoryID VALUES (?,?);", f"CC-{tag}", f"CC Cat {tag}")
        ids["cat"] = cur.fetchone()[0]
        cur.execute("INSERT INTO core.Customer (CustomerCode,CustomerName,CustomerType,DistributionCentreID) OUTPUT INSERTED.CustomerID VALUES (?,?,'Restaurant',?);", f"CC-{tag}", f"CC Cust {tag}", ids["dc"])
        ids["cust"] = cur.fetchone()[0]
        cur.execute("INSERT INTO core.Product (ProductCode,ProductName,ProductCategoryID,PrimarySupplierID,UnitOfMeasure,UnitCost,UnitPrice) OUTPUT INSERTED.ProductID VALUES (?,?,?,?, 'KG',100,150);", f"CC-{tag}", f"CC Prod {tag}", ids["cat"], ids["sup"])
        ids["prod"] = cur.fetchone()[0]
        cur.execute("INSERT INTO logistics.Carrier (CarrierCode,CarrierName,CarrierType) OUTPUT INSERTED.CarrierID VALUES (?,?,'InternalFleet');", f"CC-{tag}", f"CC Car {tag}")
        ids["car"] = cur.fetchone()[0]

        # Test A: Same SalesOrderLine (ordered=10, stock=20; D1=7, D2=7)
        cur.execute("INSERT INTO inventory.InventoryLot (ProductID,DistributionCentreID,LotNumber,ExpiryDate) OUTPUT INSERTED.InventoryLotID VALUES (?,?,?, '2028-12-31');", ids["prod"], ids["dc"], f"CC-LOT-A-{tag}")
        ids["lotA"] = cur.fetchone()[0]
        cur.execute("INSERT INTO inventory.InventoryBalance (InventoryLotID,OnHandQuantity,ReservedQuantity) VALUES (?,20,0);", ids["lotA"])
        cur.execute("INSERT INTO inventory.InventoryTransaction (InventoryLotID,MovementType,QuantityChange,SourceDocumentType,SourceDocumentID,PostingReference,OccurredAtUtc) VALUES (?,'AdjustmentIncrease',20,'StockAdjustment',98001,?,SYSUTCDATETIME());", ids["lotA"], f"CC-INIT-A-{tag}")

        cur.execute("INSERT INTO sales.SalesOrder (SourceOrderID,OrderNumber,CustomerID,DistributionCentreID,OrderDate,RequiredDeliveryDate,OrderStatus) OUTPUT INSERTED.SalesOrderID VALUES (?,?,?,?, '2026-12-30','2027-01-05','Confirmed');", f"CC-SO-A-{tag}", f"CC-ORD-A-{tag}", ids["cust"], ids["dc"])
        ids["soA"] = cur.fetchone()[0]
        cur.execute("INSERT INTO sales.SalesOrderLine (SalesOrderID,LineNumber,SourceOrderLineID,ProductID,OrderedQuantity,UnitPrice) OUTPUT INSERTED.SalesOrderLineID VALUES (?,1,?,?,10,150);", ids["soA"], f"CC-SOL-A-{tag}", ids["prod"])
        ids["solA"] = cur.fetchone()[0]

        cur.execute("INSERT INTO logistics.Delivery (SourceDeliveryID,DeliveryNumber,SalesOrderID,CustomerID,DistributionCentreID,CarrierID,PlannedDeliveryDate) OUTPUT INSERTED.DeliveryID VALUES (?,?,?,?,?,?, '2027-01-02');", f"CC-D1-{tag}", f"CC-DLV1-{tag}", ids["soA"], ids["cust"], ids["dc"], ids["car"])
        ids["d1"] = cur.fetchone()[0]
        cur.execute("INSERT INTO logistics.DeliveryLine (DeliveryID,SalesOrderID,SalesOrderLineID,LineNumber,SourceDeliveryLineID,InventoryLotID,PlannedQuantity,DispatchedQuantity) VALUES (?,?,?,1,?,?,7,7);", ids["d1"], ids["soA"], ids["solA"], f"CC-DL1-{tag}", ids["lotA"])

        cur.execute("INSERT INTO logistics.Delivery (SourceDeliveryID,DeliveryNumber,SalesOrderID,CustomerID,DistributionCentreID,CarrierID,PlannedDeliveryDate) OUTPUT INSERTED.DeliveryID VALUES (?,?,?,?,?,?, '2027-01-02');", f"CC-D2-{tag}", f"CC-DLV2-{tag}", ids["soA"], ids["cust"], ids["dc"], ids["car"])
        ids["d2"] = cur.fetchone()[0]
        cur.execute("INSERT INTO logistics.DeliveryLine (DeliveryID,SalesOrderID,SalesOrderLineID,LineNumber,SourceDeliveryLineID,InventoryLotID,PlannedQuantity,DispatchedQuantity) VALUES (?,?,?,1,?,?,7,7);", ids["d2"], ids["soA"], ids["solA"], f"CC-DL2-{tag}", ids["lotA"])

        barrier_a = threading.Barrier(2)
        res_a = [None, None]
        t1 = threading.Thread(target=dispatch_worker, args=(ids["d1"], barrier_a, res_a, 0))
        t2 = threading.Thread(target=dispatch_worker, args=(ids["d2"], barrier_a, res_a, 1))
        t1.start(); t2.start(); t1.join(); t2.join()

        ok_a = [r for r in res_a if r[0] == "OK"]
        err_a = [r for r in res_a if r[0] == "ERR" and "52012" in r[1]]
        cur.execute("SELECT OnHandQuantity FROM inventory.InventoryBalance WHERE InventoryLotID = ?;", ids["lotA"])
        onhand_a = float(cur.fetchone()[0])
        assert len(ok_a) == 1 and len(err_a) == 1 and onhand_a == 13.0, f"Test A failed: {res_a}, onhand={onhand_a}"
        print(f"PASS: Test A (Same SalesOrderLine race) -> {res_a}, OnHand={onhand_a}")

        # Test B: Same InventoryLot (OnHand=10, Reserved=2 -> Avail=8; D3=6, D4=6)
        cur.execute("INSERT INTO inventory.InventoryLot (ProductID,DistributionCentreID,LotNumber,ExpiryDate) OUTPUT INSERTED.InventoryLotID VALUES (?,?,?, '2028-12-31');", ids["prod"], ids["dc"], f"CC-LOT-B-{tag}")
        ids["lotB"] = cur.fetchone()[0]
        cur.execute("INSERT INTO inventory.InventoryBalance (InventoryLotID,OnHandQuantity,ReservedQuantity) VALUES (?,10,2);", ids["lotB"])
        cur.execute("INSERT INTO inventory.InventoryTransaction (InventoryLotID,MovementType,QuantityChange,SourceDocumentType,SourceDocumentID,PostingReference,OccurredAtUtc) VALUES (?,'AdjustmentIncrease',10,'StockAdjustment',98002,?,SYSUTCDATETIME());", ids["lotB"], f"CC-INIT-B-{tag}")

        cur.execute("INSERT INTO sales.SalesOrder (SourceOrderID,OrderNumber,CustomerID,DistributionCentreID,OrderDate,RequiredDeliveryDate,OrderStatus) OUTPUT INSERTED.SalesOrderID VALUES (?,?,?,?, '2026-12-30','2027-01-05','Confirmed');", f"CC-SO-B-{tag}", f"CC-ORD-B-{tag}", ids["cust"], ids["dc"])
        ids["soB"] = cur.fetchone()[0]
        cur.execute("INSERT INTO sales.SalesOrderLine (SalesOrderID,LineNumber,SourceOrderLineID,ProductID,OrderedQuantity,UnitPrice) OUTPUT INSERTED.SalesOrderLineID VALUES (?,1,?,?,10,150);", ids["soB"], f"CC-SOL-B1-{tag}", ids["prod"])
        ids["solB1"] = cur.fetchone()[0]
        cur.execute("INSERT INTO sales.SalesOrderLine (SalesOrderID,LineNumber,SourceOrderLineID,ProductID,OrderedQuantity,UnitPrice) OUTPUT INSERTED.SalesOrderLineID VALUES (?,2,?,?,10,150);", ids["soB"], f"CC-SOL-B2-{tag}", ids["prod"])
        ids["solB2"] = cur.fetchone()[0]

        cur.execute("INSERT INTO logistics.Delivery (SourceDeliveryID,DeliveryNumber,SalesOrderID,CustomerID,DistributionCentreID,CarrierID,PlannedDeliveryDate) OUTPUT INSERTED.DeliveryID VALUES (?,?,?,?,?,?, '2027-01-02');", f"CC-D3-{tag}", f"CC-DLV3-{tag}", ids["soB"], ids["cust"], ids["dc"], ids["car"])
        ids["d3"] = cur.fetchone()[0]
        cur.execute("INSERT INTO logistics.DeliveryLine (DeliveryID,SalesOrderID,SalesOrderLineID,LineNumber,SourceDeliveryLineID,InventoryLotID,PlannedQuantity,DispatchedQuantity) VALUES (?,?,?,1,?,?,6,6);", ids["d3"], ids["soB"], ids["solB1"], f"CC-DL3-{tag}", ids["lotB"])

        cur.execute("INSERT INTO logistics.Delivery (SourceDeliveryID,DeliveryNumber,SalesOrderID,CustomerID,DistributionCentreID,CarrierID,PlannedDeliveryDate) OUTPUT INSERTED.DeliveryID VALUES (?,?,?,?,?,?, '2027-01-02');", f"CC-D4-{tag}", f"CC-DLV4-{tag}", ids["soB"], ids["cust"], ids["dc"], ids["car"])
        ids["d4"] = cur.fetchone()[0]
        cur.execute("INSERT INTO logistics.DeliveryLine (DeliveryID,SalesOrderID,SalesOrderLineID,LineNumber,SourceDeliveryLineID,InventoryLotID,PlannedQuantity,DispatchedQuantity) VALUES (?,?,?,1,?,?,6,6);", ids["d4"], ids["soB"], ids["solB2"], f"CC-DL4-{tag}", ids["lotB"])

        barrier_b = threading.Barrier(2)
        res_b = [None, None]
        t3 = threading.Thread(target=dispatch_worker, args=(ids["d3"], barrier_b, res_b, 0))
        t4 = threading.Thread(target=dispatch_worker, args=(ids["d4"], barrier_b, res_b, 1))
        t3.start(); t4.start(); t3.join(); t4.join()

        ok_b = [r for r in res_b if r[0] == "OK"]
        err_b = [r for r in res_b if r[0] == "ERR" and "52015" in r[1]]
        cur.execute("SELECT OnHandQuantity, ReservedQuantity, AvailableQuantity FROM inventory.InventoryBalance WHERE InventoryLotID = ?;", ids["lotB"])
        onhand_b, res_qty_b, avail_b = [float(x) for x in cur.fetchone()]
        assert len(ok_b) == 1 and len(err_b) == 1 and onhand_b == 4.0 and res_qty_b == 2.0 and avail_b == 2.0, f"Test B failed: {res_b}, bal={(onhand_b, res_qty_b, avail_b)}"
        print(f"PASS: Test B (Same InventoryLot race) -> {res_b}, OnHand={onhand_b}, Reserved={res_qty_b}, Available={avail_b}")

        # Verify both lots reconciled before cleanup
        cur.execute("SELECT COUNT(*) FROM inventory.vw_InventoryReconciliation WHERE InventoryLotID IN (?, ?) AND IsReconciled = 0;", ids["lotA"], ids["lotB"])
        unrec = cur.fetchone()[0]
        assert unrec == 0, f"Unreconciled inventory rows: {unrec}"
        print("PASS: Inventory reconciliation balanced for both concurrency test lots.")

    finally:
        # Strict targeted cleanup of CC-<tag> rows only
        dlvs = [ids[k] for k in ("d1", "d2", "d3", "d4") if k in ids]
        lots = [ids[k] for k in ("lotA", "lotB") if k in ids]
        sos = [ids[k] for k in ("soA", "soB") if k in ids]
        if dlvs:
            ph = ",".join("?" * len(dlvs))
            cur.execute(f"DELETE FROM logistics.DeliveryEvent WHERE DeliveryID IN ({ph});", *dlvs)
            cur.execute(f"DELETE FROM logistics.DeliveryLine WHERE DeliveryID IN ({ph});", *dlvs)
            cur.execute(f"DELETE FROM logistics.Delivery WHERE DeliveryID IN ({ph});", *dlvs)
        if lots:
            ph = ",".join("?" * len(lots))
            cur.execute(f"DELETE FROM inventory.InventoryTransaction WHERE InventoryLotID IN ({ph});", *lots)
            cur.execute(f"DELETE FROM inventory.InventoryBalance WHERE InventoryLotID IN ({ph});", *lots)
            cur.execute(f"DELETE FROM inventory.InventoryLot WHERE InventoryLotID IN ({ph});", *lots)
        if sos:
            ph = ",".join("?" * len(sos))
            cur.execute(f"DELETE FROM sales.SalesOrderLine WHERE SalesOrderID IN ({ph});", *sos)
            cur.execute(f"DELETE FROM sales.SalesOrder WHERE SalesOrderID IN ({ph});", *sos)
        if "car" in ids:
            cur.execute("DELETE FROM logistics.Carrier WHERE CarrierID = ?;", ids["car"])
        if "prod" in ids:
            cur.execute("DELETE FROM core.Product WHERE ProductID = ?;", ids["prod"])
        if "cust" in ids:
            cur.execute("DELETE FROM core.Customer WHERE CustomerID = ?;", ids["cust"])
        if "cat" in ids:
            cur.execute("DELETE FROM core.ProductCategory WHERE ProductCategoryID = ?;", ids["cat"])
        if "sup" in ids:
            cur.execute("DELETE FROM core.Supplier WHERE SupplierID = ?;", ids["sup"])
        if "dc" in ids:
            cur.execute("DELETE FROM core.DistributionCentre WHERE DistributionCentreID = ?;", ids["dc"])

        post_counts = table_counts()
        diffs = {k: (pre_counts[k], post_counts[k]) for k in pre_counts if pre_counts[k] != post_counts[k]}
        conn.close()
        if diffs:
            raise RuntimeError(f"CLEANUP DRIFT DETECTED: {diffs}")
        print("PASS: Concurrency test cleanup verified — all 22 table row counts identical to pre-test baseline.")


if __name__ == "__main__":
    main()
