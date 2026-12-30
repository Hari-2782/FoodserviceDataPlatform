"""Sales & Logistics generation executed strictly via usp_DispatchDelivery & usp_ConfirmDelivery."""

from __future__ import annotations

import json
from datetime import timedelta
from decimal import Decimal
from typing import Sequence
import pyodbc

from .config import DatagenProfile, validate_run_id
from .masters import MasterDataset
from .rng import EntityRngFactory, make_code, q_money, q_qty, q_rate, run_like_pattern


def _assert_dispatch_result(row: tuple | None, delivery_id: int, expected_lines: int) -> None:
    """Validate usp_DispatchDelivery returned an explicit Dispatched confirmation."""
    if row is None or len(row) < 3:
        raise RuntimeError(f"usp_DispatchDelivery returned no result row for DeliveryID={delivery_id}.")
    ret_id, status, ledger_rows = int(row[0]), str(row[1]), int(row[2])
    if ret_id != delivery_id:
        raise RuntimeError(
            f"usp_DispatchDelivery returned mismatched DeliveryID={ret_id} (expected {delivery_id})."
        )
    if status != "Dispatched":
        raise RuntimeError(
            f"usp_DispatchDelivery returned unexpected DispatchResult='{status}' for DeliveryID={delivery_id}."
        )
    if ledger_rows != expected_lines:
        raise RuntimeError(
            f"usp_DispatchDelivery inserted {ledger_rows} ledger rows for DeliveryID={delivery_id} "
            f"(expected {expected_lines})."
        )


def _assert_confirm_result(
    row: tuple | None,
    delivery_id: int,
    expected_outcome: str,
    expected_lines: int,
) -> None:
    """Validate usp_ConfirmDelivery returned an explicit Confirmed outcome."""
    if row is None or len(row) < 4:
        raise RuntimeError(f"usp_ConfirmDelivery returned no result row for DeliveryID={delivery_id}.")
    ret_id, status, outcome, lines_updated = int(row[0]), str(row[1]), str(row[2]), int(row[3])
    if ret_id != delivery_id:
        raise RuntimeError(
            f"usp_ConfirmDelivery returned mismatched DeliveryID={ret_id} (expected {delivery_id})."
        )
    if status != "Confirmed":
        raise RuntimeError(
            f"usp_ConfirmDelivery returned unexpected ConfirmationResult='{status}' for DeliveryID={delivery_id}."
        )
    if outcome != expected_outcome:
        raise RuntimeError(
            f"usp_ConfirmDelivery returned OutcomeStatus='{outcome}' (expected '{expected_outcome}') "
            f"for DeliveryID={delivery_id}."
        )
    if lines_updated != expected_lines:
        raise RuntimeError(
            f"usp_ConfirmDelivery updated {lines_updated} line(s) for DeliveryID={delivery_id} "
            f"(expected {expected_lines})."
        )


def _build_partial_delivery_payload(
    line_quantities: Sequence[tuple[int, Decimal]],
) -> list[dict] | None:
    """Build a valid PartiallyDelivered JSON payload by short-delivering the first line >= 2.000.

    Returns None when no line is eligible so the caller falls back to Delivered
    rather than emitting an invalid PartiallyDelivered confirmation.
    """
    target_idx = next(
        (idx for idx, (_dl_id, qty) in enumerate(line_quantities) if qty >= Decimal("2.000")),
        None,
    )
    if target_idx is None:
        return None

    payload: list[dict] = []
    total_delivered = Decimal("0.000")
    has_short_line = False
    for idx, (dl_id, raw_qty) in enumerate(line_quantities):
        qty = q_qty(raw_qty)
        if idx == target_idx:
            del_q = q_qty(qty - Decimal("1.000"))
            payload.append(
                {
                    "DeliveryLineID": dl_id,
                    "DeliveredQuantity": float(del_q),
                    "ReturnedQuantity": 0,
                    "LineExceptionReason": "Short delivered",
                }
            )
            if del_q < qty:
                has_short_line = True
        else:
            del_q = qty
            payload.append(
                {
                    "DeliveryLineID": dl_id,
                    "DeliveredQuantity": float(del_q),
                    "ReturnedQuantity": 0,
                }
            )
        if del_q < 0 or del_q > qty:
            raise ValueError(
                f"Invalid partial-delivery quantity {del_q} for DeliveryLineID={dl_id} (dispatched {qty})."
            )
        total_delivered += del_q

    if total_delivered <= 0 or not has_short_line:
        return None
    return payload


def load_sales_and_logistics(
    conn: pyodbc.Connection,
    profile: DatagenProfile,
    run_id: str,
    masters: MasterDataset,
    id_maps: dict[str, dict[str, int]],
) -> dict[str, int]:
    """Generate SalesOrders, Deliveries, dispatch via SP, and confirm outcomes via SP."""
    valid_id = validate_run_id(run_id)
    factory = EntityRngFactory(profile.seed)
    rng = factory.numpy_rng("SalesLogistics")
    cur = conn.cursor()

    # Load currently available lots scoped strictly to this run_id!
    cur.execute(
        """
        SELECT
            il.InventoryLotID,
            il.ProductID,
            il.DistributionCentreID,
            ib.AvailableQuantity,
            p.UnitPrice
        FROM inventory.InventoryLot il
        INNER JOIN inventory.InventoryBalance ib ON ib.InventoryLotID = il.InventoryLotID
        INNER JOIN core.Product p ON p.ProductID = il.ProductID
        WHERE il.LotNumber LIKE ? ESCAPE '\\'
          AND ib.AvailableQuantity > 0
          AND (il.ExpiryDate IS NULL OR il.ExpiryDate >= CAST(SYSUTCDATETIME() AS DATE))
        ORDER BY il.DistributionCentreID, il.InventoryLotID;
        """,
        run_like_pattern(valid_id, "LOT"),
    )
    available_by_dc: dict[int, list[dict]] = {}
    for lot_id, pid, dc_id, avail, price in cur.fetchall():
        available_by_dc.setdefault(int(dc_id), []).append(
            {
                "lot_id": int(lot_id),
                "product_id": int(pid),
                "available": Decimal(str(avail)),
                "price": Decimal(str(price)),
            }
        )

    # Customer list with home DC
    customers = [
        (id_maps["customer"][code], id_maps["dc"][dc_code])
        for code, _name, _ctype, _e, _ph, _ci, _pr, dc_code in masters.customers
        if id_maps["dc"][dc_code] in available_by_dc
    ]
    if not customers:
        raise RuntimeError("No stocked distribution centres found for run_id.")

    # Vehicles grouped by carrier
    vehicles_by_car: dict[int, list[int]] = {}
    for code, car_code, _dc, _vt, _pl in masters.vehicles:
        vehicles_by_car.setdefault(id_maps["carrier"][car_code], []).append(id_maps["vehicle"][code])
    car_ids = list(vehicles_by_car.keys())

    so_count = 0
    sol_count = 0
    dlv_count = 0
    dlvl_count = 0
    dispatched_count = 0
    confirmed_count = 0
    cancelled_count = 0

    day_span = max(1, (profile.end_date - profile.start_date).days - 5)

    for so_idx in range(1, profile.sales_orders + 1):
        cust_id, dc_id = customers[int(rng.integers(0, len(customers)))]
        dc_lots = [lt for lt in available_by_dc[dc_id] if lt["available"] >= Decimal("1.000")]
        if not dc_lots:
            continue

        order_date = profile.start_date + timedelta(days=int(rng.integers(0, day_span)))
        req_date = order_date + timedelta(days=int(rng.integers(1, 5)))
        so_code = make_code(run_id, "SO", so_idx, width=5, max_len=40)

        n_lines = int(rng.integers(profile.min_so_lines, profile.max_so_lines + 1))
        pick_n = min(n_lines, len(dc_lots))
        chosen_idx = rng.choice(len(dc_lots), size=pick_n, replace=False)

        so_lines_spec = []
        sub_total = Decimal("0.0000")
        disc_total = Decimal("0.0000")
        for line_no, li in enumerate(chosen_idx, start=1):
            lot = dc_lots[int(li)]
            max_q = min(int(lot["available"]), 8)
            if max_q < 1:
                continue
            qty = q_qty(int(rng.integers(1, max_q + 1)))
            unit_price = q_money(lot["price"])
            disc_rate = q_rate(rng.choice([0.0, 0.0, 0.05, 0.10]))
            gross = q_money(qty * unit_price)
            disc_amt = q_money(gross * disc_rate)
            sub_total += gross
            disc_total += disc_amt
            so_lines_spec.append((line_no, lot, qty, unit_price, disc_rate, disc_amt))

        if not so_lines_spec:
            continue

        tax_total = q_money((sub_total - disc_total) * Decimal("0.15"))
        order_total = q_money((sub_total - disc_total) + tax_total)

        cur.execute(
            """INSERT INTO sales.SalesOrder
               (SourceSystemCode, SourceOrderID, OrderNumber, CustomerID, DistributionCentreID,
                OrderDate, RequiredDeliveryDate, OrderStatus, SubTotalAmount, DiscountTotalAmount,
                TaxTotalAmount, OrderTotalAmount)
               OUTPUT INSERTED.SalesOrderID
               VALUES ('SYN_GEN', ?, ?, ?, ?, ?, ?, 'Confirmed', ?, ?, ?, ?);""",
            so_code, so_code, cust_id, dc_id, order_date, req_date,
            sub_total, disc_total, tax_total, order_total,
        )
        so_id = int(cur.fetchone()[0])
        so_count += 1

        sol_rows = []
        for line_no, lot, qty, unit_price, disc_rate, disc_amt in so_lines_spec:
            sol_code = make_code(run_id, "SOL", sol_count + 1, width=6, max_len=60)
            cur.execute(
                """INSERT INTO sales.SalesOrderLine
                   (SalesOrderID, LineNumber, SourceSystemCode, SourceOrderLineID, ProductID,
                    OrderedQuantity, UnitPrice, DiscountRate, DiscountAmount)
                   OUTPUT INSERTED.SalesOrderLineID
                   VALUES (?, ?, 'SYN_GEN', ?, ?, ?, ?, ?, ?);""",
                so_id, line_no, sol_code, lot["product_id"], qty, unit_price, disc_rate, disc_amt,
            )
            sol_rows.append((int(cur.fetchone()[0]), line_no, lot, qty))
            sol_count += 1

        # Decide outcome bucket deterministically
        roll = float(rng.random())
        c_end = profile.cancelled_delivery_rate
        p_end = c_end + profile.partial_delivery_rate
        f_end = p_end + profile.failed_delivery_rate
        r_end = f_end + profile.returned_delivery_rate

        car_id = car_ids[int(rng.integers(0, len(car_ids)))]
        veh_id = vehicles_by_car[car_id][int(rng.integers(0, len(vehicles_by_car[car_id])))]
        dlv_code = make_code(run_id, "DLV", dlv_count + 1, width=5, max_len=40)
        init_status = "Cancelled" if roll < c_end else "Planned"

        cur.execute(
            """INSERT INTO logistics.Delivery
               (SourceSystemCode, SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID,
                DistributionCentreID, CarrierID, VehicleID, RouteCode, StopSequence,
                PlannedDeliveryDate, DeliveryStatus)
               OUTPUT INSERTED.DeliveryID
               VALUES ('SYN_GEN', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);""",
            dlv_code, dlv_code, so_id, cust_id, dc_id, car_id, veh_id,
            f"SYN-{run_id}-R{(so_idx % 5) + 1:02d}", (so_idx % 10) + 1, req_date, init_status,
        )
        dlv_id = int(cur.fetchone()[0])
        dlv_count += 1

        dlv_line_ids = []
        for _sol_id, line_no, lot, qty in sol_rows:
            dlvl_code = make_code(run_id, "DLL", dlvl_count + 1, width=6, max_len=60)
            disp_q = Decimal("0.000") if init_status == "Cancelled" else qty
            cur.execute(
                """INSERT INTO logistics.DeliveryLine
                   (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceSystemCode,
                    SourceDeliveryLineID, InventoryLotID, PlannedQuantity, DispatchedQuantity)
                   OUTPUT INSERTED.DeliveryLineID
                   VALUES (?, ?, ?, ?, 'SYN_GEN', ?, ?, ?, ?);""",
                dlv_id, so_id, _sol_id, line_no, dlvl_code, lot["lot_id"], qty, disp_q,
            )
            dlv_line_ids.append((int(cur.fetchone()[0]), lot, qty))
            dlvl_count += 1

        conn.commit()

        if init_status == "Cancelled":
            cancelled_count += 1
            continue

        # Dispatch strictly via SP
        cur.execute(
            "EXEC logistics.usp_DispatchDelivery @DeliveryID = ?, @DispatchedBy = ?;",
            dlv_id,
            f"datagen:{valid_id}",
        )
        _assert_dispatch_result(cur.fetchone(), dlv_id, expected_lines=len(dlv_line_ids))
        conn.commit()
        dispatched_count += 1

        # Update in-memory available tracker after successful commit
        for _dl_id, lot, qty in dlv_line_ids:
            lot["available"] -= qty

        # Confirm strictly via SP
        expected_lines = len(dlv_line_ids)
        if roll < p_end:
            payload = _build_partial_delivery_payload([(dl_id, q) for dl_id, _l, q in dlv_line_ids])
            if payload is not None:
                expected_outcome = "PartiallyDelivered"
                cur.execute(
                    "EXEC logistics.usp_ConfirmDelivery @DeliveryID = ?, @OutcomeStatus = 'PartiallyDelivered', @LineOutcomesJson = ?, @ProofOfDeliveryRef = ?, @ConfirmedBy = ?;",
                    dlv_id, json.dumps(payload), f"POD-{dlv_code}", f"datagen:{valid_id}",
                )
            else:
                expected_outcome = "Delivered"
                cur.execute(
                    "EXEC logistics.usp_ConfirmDelivery @DeliveryID = ?, @OutcomeStatus = 'Delivered', @ProofOfDeliveryRef = ?, @ReceivedByName = 'Receiving Mgr', @ConfirmedBy = ?;",
                    dlv_id, f"POD-{dlv_code}", f"datagen:{valid_id}",
                )
        elif roll < f_end:
            expected_outcome = "Failed"
            cur.execute(
                "EXEC logistics.usp_ConfirmDelivery @DeliveryID = ?, @OutcomeStatus = 'Failed', @FailureReason = 'Customer dock closed', @ConfirmedBy = ?;",
                dlv_id, f"datagen:{valid_id}",
            )
        elif roll < r_end:
            expected_outcome = "Returned"
            payload = [
                {"DeliveryLineID": dl_id, "DeliveredQuantity": 0, "ReturnedQuantity": float(q), "LineExceptionReason": "Refused at dock"}
                for dl_id, _l, q in dlv_line_ids
            ]
            cur.execute(
                "EXEC logistics.usp_ConfirmDelivery @DeliveryID = ?, @OutcomeStatus = 'Returned', @LineOutcomesJson = ?, @ConfirmedBy = ?;",
                dlv_id, json.dumps(payload), f"datagen:{valid_id}",
            )
        else:
            expected_outcome = "Delivered"
            cur.execute(
                "EXEC logistics.usp_ConfirmDelivery @DeliveryID = ?, @OutcomeStatus = 'Delivered', @ProofOfDeliveryRef = ?, @ReceivedByName = 'Receiving Mgr', @ConfirmedBy = ?;",
                dlv_id, f"POD-{dlv_code}", f"datagen:{valid_id}",
            )
        _assert_confirm_result(cur.fetchone(), dlv_id, expected_outcome, expected_lines)
        conn.commit()
        confirmed_count += 1

    return {
        "sales.SalesOrder": so_count,
        "sales.SalesOrderLine": sol_count,
        "logistics.Delivery": dlv_count,
        "logistics.DeliveryLine": dlvl_count,
        "dispatched_deliveries": dispatched_count,
        "confirmed_deliveries": confirmed_count,
        "cancelled_deliveries": cancelled_count,
    }
