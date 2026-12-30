"""Post-generation reconciliation validation using the 4 existing database views."""

from __future__ import annotations

import pyodbc

from .config import validate_run_id
from .rng import run_like_pattern


def validate_run(conn: pyodbc.Connection, run_id: str) -> dict[str, int | bool]:
    """Run read-only reconciliation assertions strictly on SYN-<run_id>- owned rows."""
    valid_id = validate_run_id(run_id)
    prefix = run_like_pattern(valid_id)
    lot_prefix = run_like_pattern(valid_id, "LOT")
    cur = conn.cursor()

    cur.execute(
        "SELECT COUNT(*) FROM procurement.vw_PurchaseOrderReconciliation WHERE PurchaseOrderNumber LIKE ? ESCAPE '\\' AND IsFinancialReconciled = 0;",
        prefix,
    )
    po_unrec = int(cur.fetchone()[0])

    cur.execute(
        "SELECT COUNT(*) FROM inventory.vw_InventoryReconciliation WHERE LotNumber LIKE ? ESCAPE '\\' AND (IsReconciled = 0 OR VarianceQuantity <> 0);",
        lot_prefix,
    )
    inv_unrec = int(cur.fetchone()[0])

    cur.execute(
        "SELECT COUNT(*) FROM sales.vw_SalesOrderReconciliation WHERE OrderNumber LIKE ? ESCAPE '\\' AND IsReconciled = 0;",
        prefix,
    )
    so_unrec = int(cur.fetchone()[0])

    cur.execute(
        """SELECT COUNT(*) FROM logistics.vw_DeliveryReconciliation
           WHERE OrderNumber LIKE ? ESCAPE '\\'
             AND (
               DispatchedQty <> DeliveredQty + ReturnedQty + InTransitQty + PendingRedeliveryQty
                                + AwaitingReturnQty + UnreconciledReturnedQty + ResidualDispatchedQty
               OR InTransitQty < 0 OR PendingRedeliveryQty < 0 OR AwaitingReturnQty < 0
               OR UnreconciledReturnedQty < 0 OR ResidualDispatchedQty < 0
               OR DeliveredQty < 0 OR ReturnedQty < 0
             );""",
        prefix,
    )
    dlv_unrec = int(cur.fetchone()[0])

    passed = (po_unrec == 0 and inv_unrec == 0 and so_unrec == 0 and dlv_unrec == 0)
    return {
        "po_unreconciled": po_unrec,
        "inventory_unreconciled": inv_unrec,
        "sales_unreconciled": so_unrec,
        "delivery_conservation_violations": dlv_unrec,
        "passed": passed,
    }
