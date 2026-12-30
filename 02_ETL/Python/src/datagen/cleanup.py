"""Safe, FK-ordered cleanup limited strictly to verified SYN-<run_id>- owned records."""

from __future__ import annotations

from pathlib import Path
import pyodbc

from .config import GENERATED_ROOT, RunManifest, validate_run_id
from .rng import run_like_pattern, run_prefix

SYN_SOURCE_SYSTEM = "SYN_GEN"


def verify_manifest_for_cleanup(manifest: RunManifest, valid_id: str) -> None:
    """Confirm manifest explicitly proves this run is eligible for DEV-only cleanup."""
    expected_prefix = run_prefix(valid_id)
    if manifest.run_id != valid_id:
        raise RuntimeError(
            f"SAFETY ABORT: Manifest run_id '{manifest.run_id}' does not match requested '{valid_id}'."
        )
    if manifest.target_database != "DE_FOOD_SOURCE_DEV":
        raise RuntimeError(
            f"SAFETY ABORT: Manifest target_database '{manifest.target_database}' is not DE_FOOD_SOURCE_DEV."
        )
    if manifest.dry_run:
        raise RuntimeError("SAFETY ABORT: DRY_RUN manifest is not eligible for database cleanup.")
    if manifest.status not in {"COMPLETED", "FAILED"} or not manifest.cleanup_eligible:
        raise RuntimeError(
            f"SAFETY ABORT: Manifest status='{manifest.status}' (cleanup_eligible={manifest.cleanup_eligible}) "
            "is not eligible for cleanup."
        )
    if manifest.business_key_prefix != expected_prefix:
        raise RuntimeError(
            f"SAFETY ABORT: Manifest business_key_prefix '{manifest.business_key_prefix}' "
            f"!= expected '{expected_prefix}'."
        )


def _ownership_conflict_queries(valid_id: str) -> list[tuple[str, str, tuple[str, ...]]]:
    """Read-only checks refusing cleanup if any matched row fails strict ownership predicates."""
    actor = f"datagen:{valid_id}"
    return [
        (
            "procurement.PurchaseOrder.SourceSystemCode",
            "SELECT COUNT(*) FROM procurement.PurchaseOrder "
            "WHERE PurchaseOrderNumber LIKE ? ESCAPE '\\' AND SourceSystemCode <> ?;",
            (run_like_pattern(valid_id, "PO"), SYN_SOURCE_SYSTEM),
        ),
        (
            "procurement.PurchaseOrderLine.SourceSystemCode",
            "SELECT COUNT(*) FROM procurement.PurchaseOrderLine pol "
            "JOIN procurement.PurchaseOrder po ON po.PurchaseOrderID = pol.PurchaseOrderID "
            "WHERE po.PurchaseOrderNumber LIKE ? ESCAPE '\\' AND pol.SourceSystemCode <> ?;",
            (run_like_pattern(valid_id, "PO"), SYN_SOURCE_SYSTEM),
        ),
        (
            "procurement.PurchaseReceipt.SourceSystemCode",
            "SELECT COUNT(*) FROM procurement.PurchaseReceipt "
            "WHERE ReceiptNumber LIKE ? ESCAPE '\\' AND SourceSystemCode <> ?;",
            (run_like_pattern(valid_id, "GRN"), SYN_SOURCE_SYSTEM),
        ),
        (
            "procurement.PurchaseReceiptLine.SourceSystemCode",
            "SELECT COUNT(*) FROM procurement.PurchaseReceiptLine rl "
            "JOIN procurement.PurchaseReceipt pr ON pr.PurchaseReceiptID = rl.PurchaseReceiptID "
            "WHERE pr.ReceiptNumber LIKE ? ESCAPE '\\' AND rl.SourceSystemCode <> ?;",
            (run_like_pattern(valid_id, "GRN"), SYN_SOURCE_SYSTEM),
        ),
        (
            "sales.SalesOrder.SourceSystemCode",
            "SELECT COUNT(*) FROM sales.SalesOrder "
            "WHERE OrderNumber LIKE ? ESCAPE '\\' AND SourceSystemCode <> ?;",
            (run_like_pattern(valid_id, "SO"), SYN_SOURCE_SYSTEM),
        ),
        (
            "sales.SalesOrderLine.SourceSystemCode",
            "SELECT COUNT(*) FROM sales.SalesOrderLine sl "
            "JOIN sales.SalesOrder s ON s.SalesOrderID = sl.SalesOrderID "
            "WHERE s.OrderNumber LIKE ? ESCAPE '\\' AND sl.SourceSystemCode <> ?;",
            (run_like_pattern(valid_id, "SO"), SYN_SOURCE_SYSTEM),
        ),
        (
            "logistics.Delivery.SourceSystemCode",
            "SELECT COUNT(*) FROM logistics.Delivery "
            "WHERE DeliveryNumber LIKE ? ESCAPE '\\' AND SourceSystemCode <> ?;",
            (run_like_pattern(valid_id, "DLV"), SYN_SOURCE_SYSTEM),
        ),
        (
            "logistics.DeliveryLine.SourceSystemCode",
            "SELECT COUNT(*) FROM logistics.DeliveryLine dl "
            "JOIN logistics.Delivery d ON d.DeliveryID = dl.DeliveryID "
            "WHERE d.DeliveryNumber LIKE ? ESCAPE '\\' AND dl.SourceSystemCode <> ?;",
            (run_like_pattern(valid_id, "DLV"), SYN_SOURCE_SYSTEM),
        ),
        (
            "inventory.InventoryTransaction.CreatedBy",
            "SELECT COUNT(*) FROM inventory.InventoryTransaction it "
            "JOIN inventory.InventoryLot il ON il.InventoryLotID = it.InventoryLotID "
            "WHERE il.LotNumber LIKE ? ESCAPE '\\' AND ISNULL(it.CreatedBy, N'') <> ?;",
            (run_like_pattern(valid_id, "LOT"), actor),
        ),
        (
            "logistics.DeliveryEvent.RecordedBy",
            "SELECT COUNT(*) FROM logistics.DeliveryEvent de "
            "JOIN logistics.Delivery d ON d.DeliveryID = de.DeliveryID "
            "WHERE d.DeliveryNumber LIKE ? ESCAPE '\\' AND ISNULL(de.RecordedBy, N'') <> ?;",
            (run_like_pattern(valid_id, "DLV"), actor),
        ),
    ]


def _cleanup_delete_statements(valid_id: str) -> list[tuple[str, str, tuple[str, ...]]]:
    """FK-ordered DELETE statements scoped strictly to verified run ownership."""
    actor = f"datagen:{valid_id}"
    dlv_pat = run_like_pattern(valid_id, "DLV")
    so_pat = run_like_pattern(valid_id, "SO")
    lot_pat = run_like_pattern(valid_id, "LOT")
    grn_pat = run_like_pattern(valid_id, "GRN")
    po_pat = run_like_pattern(valid_id, "PO")

    return [
        (
            "logistics.DeliveryEvent",
            "DELETE de FROM logistics.DeliveryEvent de "
            "JOIN logistics.Delivery d ON d.DeliveryID = de.DeliveryID "
            "WHERE d.DeliveryNumber LIKE ? ESCAPE '\\' AND d.SourceSystemCode = ? AND de.RecordedBy = ?;",
            (dlv_pat, SYN_SOURCE_SYSTEM, actor),
        ),
        (
            "logistics.DeliveryLine",
            "DELETE dl FROM logistics.DeliveryLine dl "
            "JOIN logistics.Delivery d ON d.DeliveryID = dl.DeliveryID "
            "WHERE d.DeliveryNumber LIKE ? ESCAPE '\\' AND d.SourceSystemCode = ? AND dl.SourceSystemCode = ?;",
            (dlv_pat, SYN_SOURCE_SYSTEM, SYN_SOURCE_SYSTEM),
        ),
        (
            "logistics.Delivery",
            "DELETE FROM logistics.Delivery WHERE DeliveryNumber LIKE ? ESCAPE '\\' AND SourceSystemCode = ?;",
            (dlv_pat, SYN_SOURCE_SYSTEM),
        ),
        (
            "sales.SalesOrderLine",
            "DELETE sl FROM sales.SalesOrderLine sl "
            "JOIN sales.SalesOrder s ON s.SalesOrderID = sl.SalesOrderID "
            "WHERE s.OrderNumber LIKE ? ESCAPE '\\' AND s.SourceSystemCode = ? AND sl.SourceSystemCode = ?;",
            (so_pat, SYN_SOURCE_SYSTEM, SYN_SOURCE_SYSTEM),
        ),
        (
            "sales.SalesOrder",
            "DELETE FROM sales.SalesOrder WHERE OrderNumber LIKE ? ESCAPE '\\' AND SourceSystemCode = ?;",
            (so_pat, SYN_SOURCE_SYSTEM),
        ),
        (
            "inventory.InventoryTransaction",
            "DELETE it FROM inventory.InventoryTransaction it "
            "JOIN inventory.InventoryLot il ON il.InventoryLotID = it.InventoryLotID "
            "WHERE il.LotNumber LIKE ? ESCAPE '\\' AND it.CreatedBy = ?;",
            (lot_pat, actor),
        ),
        (
            "inventory.InventoryBalance",
            "DELETE ib FROM inventory.InventoryBalance ib "
            "JOIN inventory.InventoryLot il ON il.InventoryLotID = ib.InventoryLotID "
            "WHERE il.LotNumber LIKE ? ESCAPE '\\';",
            (lot_pat,),
        ),
        (
            "inventory.InventoryLot",
            "DELETE FROM inventory.InventoryLot WHERE LotNumber LIKE ? ESCAPE '\\';",
            (lot_pat,),
        ),
        (
            "procurement.PurchaseReceiptLine",
            "DELETE rl FROM procurement.PurchaseReceiptLine rl "
            "JOIN procurement.PurchaseReceipt pr ON pr.PurchaseReceiptID = rl.PurchaseReceiptID "
            "WHERE pr.ReceiptNumber LIKE ? ESCAPE '\\' AND pr.SourceSystemCode = ? AND rl.SourceSystemCode = ?;",
            (grn_pat, SYN_SOURCE_SYSTEM, SYN_SOURCE_SYSTEM),
        ),
        (
            "procurement.PurchaseReceipt",
            "DELETE FROM procurement.PurchaseReceipt WHERE ReceiptNumber LIKE ? ESCAPE '\\' AND SourceSystemCode = ?;",
            (grn_pat, SYN_SOURCE_SYSTEM),
        ),
        (
            "procurement.PurchaseOrderLine",
            "DELETE pol FROM procurement.PurchaseOrderLine pol "
            "JOIN procurement.PurchaseOrder po ON po.PurchaseOrderID = pol.PurchaseOrderID "
            "WHERE po.PurchaseOrderNumber LIKE ? ESCAPE '\\' AND po.SourceSystemCode = ? AND pol.SourceSystemCode = ?;",
            (po_pat, SYN_SOURCE_SYSTEM, SYN_SOURCE_SYSTEM),
        ),
        (
            "procurement.PurchaseOrder",
            "DELETE FROM procurement.PurchaseOrder WHERE PurchaseOrderNumber LIKE ? ESCAPE '\\' AND SourceSystemCode = ?;",
            (po_pat, SYN_SOURCE_SYSTEM),
        ),
        (
            "logistics.Vehicle",
            "DELETE FROM logistics.Vehicle WHERE VehicleCode LIKE ? ESCAPE '\\';",
            (run_like_pattern(valid_id, "VEH"),),
        ),
        (
            "logistics.Carrier",
            "DELETE FROM logistics.Carrier WHERE CarrierCode LIKE ? ESCAPE '\\';",
            (run_like_pattern(valid_id, "CAR"),),
        ),
        (
            "core.Customer",
            "DELETE FROM core.Customer WHERE CustomerCode LIKE ? ESCAPE '\\';",
            (run_like_pattern(valid_id, "CUS"),),
        ),
        (
            "core.Product",
            "DELETE FROM core.Product WHERE ProductCode LIKE ? ESCAPE '\\';",
            (run_like_pattern(valid_id, "PRD"),),
        ),
        (
            "core.ProductCategory_children",
            "DELETE FROM core.ProductCategory WHERE CategoryCode LIKE ? ESCAPE '\\' AND ParentCategoryID IS NOT NULL;",
            (run_like_pattern(valid_id, "CAT"),),
        ),
        (
            "core.ProductCategory_roots",
            "DELETE FROM core.ProductCategory WHERE CategoryCode LIKE ? ESCAPE '\\' AND ParentCategoryID IS NULL;",
            (run_like_pattern(valid_id, "CAT"),),
        ),
        (
            "core.Supplier",
            "DELETE FROM core.Supplier WHERE SupplierCode LIKE ? ESCAPE '\\';",
            (run_like_pattern(valid_id, "SUP"),),
        ),
        (
            "core.DistributionCentre",
            "DELETE FROM core.DistributionCentre WHERE CentreCode LIKE ? ESCAPE '\\';",
            (run_like_pattern(valid_id, "DC"),),
        ),
    ]


def verify_db_ownership(cur: pyodbc.Cursor, valid_id: str) -> None:
    """Verify connected DB identity and confirm zero ownership conflicts before deleting."""
    cur.execute("SELECT DB_NAME();")
    row = cur.fetchone()
    actual_db = str(row[0]) if row else ""
    if actual_db != "DE_FOOD_SOURCE_DEV":
        raise RuntimeError(
            f"SAFETY ABORT: Connected database '{actual_db}' != DE_FOOD_SOURCE_DEV."
        )

    conflicts: list[str] = []
    for label, sql, params in _ownership_conflict_queries(valid_id):
        cur.execute(sql, *params)
        cnt = int(cur.fetchone()[0])
        if cnt > 0:
            conflicts.append(f"{label}={cnt}")
    if conflicts:
        raise RuntimeError(
            f"OWNERSHIP ABORT: Unverified rows matched run '{valid_id}' "
            f"({', '.join(conflicts)}). Refusing cleanup."
        )


def cleanup_run(
    conn: pyodbc.Connection,
    run_id: str,
    *,
    manifest_root: Path = GENERATED_ROOT,
) -> dict[str, int]:
    """Delete strictly verified records belonging to run_id in FK order inside one transaction."""
    valid_id = validate_run_id(run_id)
    manifest = RunManifest.load(valid_id, root=manifest_root)
    verify_manifest_for_cleanup(manifest, valid_id)

    cur = conn.cursor()
    verify_db_ownership(cur, valid_id)

    deleted: dict[str, int] = {}
    try:
        for label, sql, params in _cleanup_delete_statements(valid_id):
            cur.execute(sql, *params)
            deleted[label] = cur.rowcount
        conn.commit()
    except Exception:
        conn.rollback()
        raise

    manifest.mark_finished("CLEANED_UP")
    manifest.save(root=manifest_root)
    return deleted
