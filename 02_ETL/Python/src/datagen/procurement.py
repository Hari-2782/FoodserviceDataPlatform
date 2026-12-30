"""Procurement generation + inventory posting strictly via inventory.usp_PostPurchaseReceipt."""

from __future__ import annotations

from datetime import timedelta
from decimal import Decimal
import pyodbc

from .config import DatagenProfile
from .masters import MasterDataset
from .rng import EntityRngFactory, make_code, q_money, q_qty, q_rate


def _assert_post_receipt_result(row: tuple | None, receipt_id: int, expected_min_rows: int = 1) -> int:
    """Validate usp_PostPurchaseReceipt returned an explicit Posted confirmation."""
    if row is None or len(row) < 3:
        raise RuntimeError(f"usp_PostPurchaseReceipt returned no result row for PurchaseReceiptID={receipt_id}.")
    ret_id, status, ledger_rows = int(row[0]), str(row[1]), int(row[2])
    if ret_id != receipt_id:
        raise RuntimeError(
            f"usp_PostPurchaseReceipt returned mismatched PurchaseReceiptID={ret_id} (expected {receipt_id})."
        )
    if status != "Posted":
        raise RuntimeError(
            f"usp_PostPurchaseReceipt returned unexpected PostingResult='{status}' for PurchaseReceiptID={receipt_id}."
        )
    if ledger_rows < expected_min_rows:
        raise RuntimeError(
            f"usp_PostPurchaseReceipt inserted {ledger_rows} ledger rows for PurchaseReceiptID={receipt_id} "
            f"(expected >= {expected_min_rows})."
        )
    return ledger_rows


def load_procurement_and_post_receipts(
    conn: pyodbc.Connection,
    profile: DatagenProfile,
    run_id: str,
    masters: MasterDataset,
    id_maps: dict[str, dict[str, int]],
) -> dict[str, int]:
    """Create POs, PO lines, receipts, receipt lines, and post stock through usp_PostPurchaseReceipt."""
    factory = EntityRngFactory(profile.seed)
    rng = factory.numpy_rng("Procurement")
    cur = conn.cursor()

    dc_ids = list(id_maps["dc"].values())
    sup_ids = list(id_maps["supplier"].values())
    prod_meta = [
        (id_maps["product"][code], id_maps["supplier"][sup_code], cost, bool(is_per))
        for code, _name, _cat, sup_code, _uom, cost, _price, is_per in masters.products
    ]
    day_span = max(1, (profile.end_date - profile.start_date).days - 15)

    po_count = 0
    pol_count = 0
    rec_count = 0
    recl_count = 0
    posted_count = 0
    ledger_rows = 0

    for po_idx in range(1, profile.purchase_orders + 1):
        po_code = make_code(run_id, "PO", po_idx, width=5, max_len=40)
        order_date = profile.start_date + timedelta(days=int(rng.integers(0, day_span)))
        exp_date = order_date + timedelta(days=int(rng.integers(2, 10)))
        dc_id = dc_ids[int(rng.integers(0, len(dc_ids)))]

        # Choose line count and products
        n_lines = max(1, int(rng.integers(max(1, profile.avg_po_lines - 1), profile.avg_po_lines + 2)))
        chosen_idx = rng.choice(len(prod_meta), size=min(n_lines, len(prod_meta)), replace=False)

        # Preferred supplier from first product unless alternate supplier selected
        first_sup = prod_meta[int(chosen_idx[0])][1]
        sup_id = sup_ids[int(rng.integers(0, len(sup_ids)))] if rng.random() < profile.alternate_supplier_rate else first_sup

        lines_spec = []
        sub_total = Decimal("0.0000")
        disc_total = Decimal("0.0000")
        for line_no, p_i in enumerate(chosen_idx, start=1):
            pid, _psup, base_cost, is_per = prod_meta[int(p_i)]
            qty = q_qty(int(rng.integers(30, 120)))
            unit_cost = q_money(base_cost)
            disc_rate = q_rate(rng.choice([0.0, 0.0, 0.05, 0.10]))
            gross = q_money(qty * unit_cost)
            disc_amt = q_money(gross * disc_rate)
            sub_total += gross
            disc_total += disc_amt
            lines_spec.append((line_no, pid, qty, unit_cost, disc_rate, disc_amt, is_per))

        tax_total = q_money((sub_total - disc_total) * Decimal("0.15"))
        order_total = q_money((sub_total - disc_total) + tax_total)
        is_partial = bool(rng.random() < profile.partial_receipt_rate)
        po_status = "PartiallyReceived" if is_partial else "FullyReceived"

        cur.execute(
            """INSERT INTO procurement.PurchaseOrder
               (SourceSystemCode, SourcePurchaseOrderID, PurchaseOrderNumber, SupplierID,
                DistributionCentreID, OrderDate, ExpectedDeliveryDate, OrderStatus,
                SubTotalAmount, DiscountTotalAmount, TaxTotalAmount, OrderTotalAmount)
               OUTPUT INSERTED.PurchaseOrderID
               VALUES ('SYN_GEN', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);""",
            po_code, po_code, sup_id, dc_id, order_date, exp_date, po_status,
            sub_total, disc_total, tax_total, order_total,
        )
        po_id = int(cur.fetchone()[0])
        po_count += 1

        pol_ids = []
        for line_no, pid, qty, unit_cost, disc_rate, disc_amt, is_per in lines_spec:
            pol_code = make_code(run_id, "POL", pol_count + 1, width=6, max_len=60)
            cur.execute(
                """INSERT INTO procurement.PurchaseOrderLine
                   (PurchaseOrderID, LineNumber, SourceSystemCode, SourcePurchaseOrderLineID,
                    ProductID, OrderedQuantity, UnitCost, DiscountRate, DiscountAmount)
                   OUTPUT INSERTED.PurchaseOrderLineID
                   VALUES (?, ?, 'SYN_GEN', ?, ?, ?, ?, ?, ?);""",
                po_id, line_no, pol_code, pid, qty, unit_cost, disc_rate, disc_amt,
            )
            pol_ids.append((int(cur.fetchone()[0]), line_no, qty, is_per))
            pol_count += 1

        # Receipt (status 'Received' before posting through SP)
        rec_code = make_code(run_id, "GRN", rec_count + 1, width=5, max_len=40)
        rec_date = order_date + timedelta(days=int(rng.integers(1, 7)))
        cur.execute(
            """INSERT INTO procurement.PurchaseReceipt
               (SourceSystemCode, SourceReceiptID, ReceiptNumber, PurchaseOrderID,
                ReceiptDate, SupplierDeliveryNote, ReceiptStatus)
               OUTPUT INSERTED.PurchaseReceiptID
               VALUES ('SYN_GEN', ?, ?, ?, ?, ?, 'Received');""",
            rec_code, rec_code, po_id, rec_date, f"DN-{rec_code}",
        )
        rec_id = int(cur.fetchone()[0])
        rec_count += 1

        for rline_no, (pol_id, _ln, ordered_qty, is_per) in enumerate(pol_ids, start=1):
            recl_code = make_code(run_id, "GRL", recl_count + 1, width=6, max_len=60)
            if is_partial:
                recv_qty = q_qty(max(Decimal("1.000"), ordered_qty * Decimal("0.800")))
                rej_qty = q_qty(Decimal("1.000")) if recv_qty > Decimal("2.000") else Decimal("0.000")
            else:
                recv_qty = ordered_qty
                rej_qty = Decimal("0.000")
            acc_qty = q_qty(recv_qty - rej_qty)
            lot_num = f"SYN-{run_id}-LOT-{po_idx:04d}-{rline_no:02d}"
            expiry = rec_date + timedelta(days=int(rng.integers(90, 365))) if is_per else rec_date + timedelta(days=730)
            reason = "Minor packaging damage" if rej_qty > 0 else None

            cur.execute(
                """INSERT INTO procurement.PurchaseReceiptLine
                   (PurchaseReceiptID, PurchaseOrderID, PurchaseOrderLineID, LineNumber,
                    SourceSystemCode, SourceReceiptLineID, ReceivedQuantity, AcceptedQuantity,
                    RejectedQuantity, RejectionReason, LotNumber, ExpiryDate)
                   VALUES (?, ?, ?, ?, 'SYN_GEN', ?, ?, ?, ?, ?, ?, ?);""",
                rec_id, po_id, pol_id, rline_no, recl_code, recv_qty, acc_qty, rej_qty, reason, lot_num, expiry,
            )
            recl_count += 1

        conn.commit()

        # Post accepted stock strictly through the existing inventory stored procedure
        cur.execute(
            "EXEC inventory.usp_PostPurchaseReceipt @PurchaseReceiptID = ?, @PostedBy = ?;",
            rec_id,
            f"datagen:{run_id}",
        )
        inserted = _assert_post_receipt_result(cur.fetchone(), rec_id, expected_min_rows=len(pol_ids))
        posted_count += 1
        ledger_rows += inserted
        conn.commit()

    return {
        "procurement.PurchaseOrder": po_count,
        "procurement.PurchaseOrderLine": pol_count,
        "procurement.PurchaseReceipt": rec_count,
        "procurement.PurchaseReceiptLine": recl_count,
        "posted_receipts": posted_count,
        "receipt_ledger_rows": ledger_rows,
    }
