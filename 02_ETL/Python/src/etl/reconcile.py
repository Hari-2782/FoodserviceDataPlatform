"""Source-to-Warehouse reconciliation using all 4 source vw_*Reconciliation views and fact parity."""

from __future__ import annotations

from decimal import Decimal
import pyodbc
from pydantic import BaseModel, Field

from .config import EtlSettings
from .control.repository import ControlRepository
from .db import DatabaseConnectionManager, drain_cursor
from .exceptions import DataQualityError
from .logging_config import CorrelatedLogger
from .models import BatchRunRecord, DataQualityRecord


class ReconciliationCheck(BaseModel):
    rule_code: str
    rule_name: str
    target_object: str
    expected_value: str
    actual_value: str
    passed: bool


class DeliveryOtifReport(BaseModel):
    total_lines: int
    cancelled_lines: int
    known_otif_lines: int
    known_otif_passed: int
    known_otif_rate_pct: Decimal
    unknown_otif_line_count: int
    unknown_otif_pct: Decimal


class ReconciliationSummary(BaseModel):
    batch_id: int
    checks: list[ReconciliationCheck] = Field(default_factory=list)
    all_passed: bool = True
    otif_report: DeliveryOtifReport | None = None


def compute_otif_report(
    *,
    total_lines: int,
    cancelled_lines: int,
    known_otif_lines: int,
    known_otif_passed: int,
    unknown_otif_line_count: int,
) -> DeliveryOtifReport:
    """Compute Known-outcome OTIF rate plus UnknownOTIFLineCount and UnknownOTIFPct."""
    non_cancelled = max(0, total_lines - cancelled_lines)
    known_rate = (
        (Decimal(known_otif_passed) * Decimal("100") / Decimal(known_otif_lines)).quantize(Decimal("0.01"))
        if known_otif_lines > 0
        else Decimal("0.00")
    )
    unknown_pct = (
        (Decimal(unknown_otif_line_count) * Decimal("100") / Decimal(non_cancelled)).quantize(Decimal("0.01"))
        if non_cancelled > 0
        else Decimal("0.00")
    )
    return DeliveryOtifReport(
        total_lines=total_lines,
        cancelled_lines=cancelled_lines,
        known_otif_lines=known_otif_lines,
        known_otif_passed=known_otif_passed,
        known_otif_rate_pct=known_rate,
        unknown_otif_line_count=unknown_otif_line_count,
        unknown_otif_pct=unknown_pct,
    )


class ReconciliationEngine:
    """Reconciles DE_FOOD_SOURCE_DEV (including all 4 recon views) against DE_FOOD_DW[_TEST]."""

    def __init__(
        self,
        settings: EtlSettings,
        db_manager: DatabaseConnectionManager,
        control_repo: ControlRepository,
        logger: CorrelatedLogger,
    ) -> None:
        self.settings = settings
        self.db_manager = db_manager
        self.control_repo = control_repo
        self.logger = logger

    def _query_one(self, conn: pyodbc.Connection, sql: str) -> tuple:
        cur = conn.cursor()
        try:
            cur.execute(sql)
            row = cur.fetchone()
            drain_cursor(cur)
            return tuple(row) if row is not None else ()
        finally:
            try:
                cur.close()
            except Exception:
                pass

    def reconcile_batch(
        self,
        ctl_conn: pyodbc.Connection,
        *,
        batch: BatchRunRecord,
        src_conn: pyodbc.Connection | None = None,
        dw_conn: pyodbc.Connection | None = None,
    ) -> ReconciliationSummary:
        """Run all 4 source reconciliation views + 5 fact parity checks; fail fast on any mismatch."""
        if src_conn is not None and dw_conn is not None:
            return self._execute_reconciliation(src_conn, dw_conn, ctl_conn, batch=batch)

        with self.db_manager.connect("source", allow_write=False, autocommit=True) as s_conn:
            with self.db_manager.connect("dw", allow_write=False, autocommit=True) as d_conn:
                return self._execute_reconciliation(s_conn, d_conn, ctl_conn, batch=batch)

    def _execute_reconciliation(
        self,
        src_conn: pyodbc.Connection,
        dw_conn: pyodbc.Connection,
        ctl_conn: pyodbc.Connection,
        *,
        batch: BatchRunRecord,
    ) -> ReconciliationSummary:
        checks: list[ReconciliationCheck] = []

        def add_check(code: str, name: str, target: str, expected, actual) -> None:
            passed = expected == actual
            checks.append(
                ReconciliationCheck(
                    rule_code=code,
                    rule_name=name,
                    target_object=target,
                    expected_value=str(expected),
                    actual_value=str(actual),
                    passed=passed,
                )
            )
            self.control_repo.record_dq_result(
                ctl_conn,
                DataQualityRecord(
                    batch_id=batch.batch_id,
                    rule_code=code,
                    rule_name=name,
                    target_object=target,
                    severity="Info" if passed else "Critical",
                    passed=passed,
                    expected_value=str(expected),
                    actual_value=str(actual),
                ),
            )

        # 1. sales.vw_SalesOrderReconciliation vs dw.FactSales
        s_so_unrec, s_so_lines, s_so_net, s_so_tax, s_so_tot = self._query_one(
            src_conn,
            """
            SELECT
                SUM(CASE WHEN IsReconciled = 0 THEN 1 ELSE 0 END),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN LineCount ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN LineSubTotalAmount - LineDiscountTotalAmount ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN TaxTotalAmount ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN HeaderOrderTotalAmount ELSE 0 END), 0)
            FROM [sales].[vw_SalesOrderReconciliation];
            """,
        )
        d_so_lines, d_so_net, d_so_tax, d_so_tot = self._query_one(
            dw_conn,
            """
            SELECT
                COUNT(*),
                COALESCE(SUM(NetLineTotal), 0),
                COALESCE(SUM(AllocatedTaxAmount), 0),
                COALESCE(SUM(LineTotalWithTax), 0)
            FROM [dw].[FactSales]
            WHERE IsOrderDeleted = 0 AND IsLineDeleted = 0;
            """,
        )
        add_check("RECON_SRC_SALES_VIEW", "Source vw_SalesOrderReconciliation zero violations", "sales.vw_SalesOrderReconciliation", 0, int(s_so_unrec or 0))
        add_check("RECON_FACT_SALES_CNT", "FactSales active row count matches source", "dw.FactSales", int(s_so_lines), int(d_so_lines))
        add_check("RECON_FACT_SALES_NET", "FactSales active NetLineTotal matches source", "dw.FactSales", Decimal(s_so_net), Decimal(d_so_net))
        add_check("RECON_FACT_SALES_TAX", "FactSales active AllocatedTaxAmount matches source", "dw.FactSales", Decimal(s_so_tax), Decimal(d_so_tax))
        add_check("RECON_FACT_SALES_TOT", "FactSales active LineTotalWithTax matches source", "dw.FactSales", Decimal(s_so_tot), Decimal(d_so_tot))

        # 2. procurement.vw_PurchaseOrderReconciliation vs dw.FactPurchase & dw.FactPurchaseReceipt
        s_po_unrec, s_po_lines, s_po_net, s_po_tax, s_pr_rec, s_pr_acc, s_pr_rej = self._query_one(
            src_conn,
            """
            SELECT
                SUM(CASE WHEN IsFinancialReconciled = 0 OR IsOverAccepted = 1 THEN 1 ELSE 0 END),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN LineCount ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN LineSubTotalAmount - LineDiscountTotalAmount ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN TaxTotalAmount ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN TotalReceivedQty ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN TotalAcceptedQty ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsDeleted = 0 THEN TotalRejectedQty ELSE 0 END), 0)
            FROM [procurement].[vw_PurchaseOrderReconciliation];
            """,
        )
        d_po_lines, d_po_net, d_po_tax = self._query_one(
            dw_conn,
            """
            SELECT COUNT(*), COALESCE(SUM(NetLineTotal), 0), COALESCE(SUM(AllocatedTaxAmount), 0)
            FROM [dw].[FactPurchase]
            WHERE IsOrderDeleted = 0 AND IsLineDeleted = 0;
            """,
        )
        d_pr_rec, d_pr_acc, d_pr_rej = self._query_one(
            dw_conn,
            """
            SELECT COALESCE(SUM(ReceivedQuantity), 0), COALESCE(SUM(AcceptedQuantity), 0), COALESCE(SUM(RejectedQuantity), 0)
            FROM [dw].[FactPurchaseReceipt]
            WHERE IsReceiptDeleted = 0 AND IsLineDeleted = 0 AND IsOrderDeleted = 0;
            """,
        )
        add_check("RECON_SRC_PO_VIEW", "Source vw_PurchaseOrderReconciliation zero violations", "procurement.vw_PurchaseOrderReconciliation", 0, int(s_po_unrec or 0))
        add_check("RECON_FACT_PO_CNT", "FactPurchase active row count matches source", "dw.FactPurchase", int(s_po_lines), int(d_po_lines))
        add_check("RECON_FACT_PO_NET", "FactPurchase active NetLineTotal matches source", "dw.FactPurchase", Decimal(s_po_net), Decimal(d_po_net))
        add_check("RECON_FACT_PO_TAX", "FactPurchase active AllocatedTaxAmount matches source", "dw.FactPurchase", Decimal(s_po_tax), Decimal(d_po_tax))
        add_check("RECON_FACT_PR_REC", "FactPurchaseReceipt ReceivedQuantity matches source", "dw.FactPurchaseReceipt", Decimal(s_pr_rec), Decimal(d_pr_rec))
        add_check("RECON_FACT_PR_ACC", "FactPurchaseReceipt AcceptedQuantity matches source", "dw.FactPurchaseReceipt", Decimal(s_pr_acc), Decimal(d_pr_acc))
        add_check("RECON_FACT_PR_REJ", "FactPurchaseReceipt RejectedQuantity matches source", "dw.FactPurchaseReceipt", Decimal(s_pr_rej), Decimal(d_pr_rej))

        # 3. inventory.vw_InventoryReconciliation vs dw.FactInventoryTransaction
        s_inv_unrec, s_inv_cnt, s_inv_net = self._query_one(
            src_conn,
            """
            SELECT
                SUM(CASE WHEN IsReconciled = 0 THEN 1 ELSE 0 END),
                COALESCE(SUM(TransactionCount), 0),
                COALESCE(SUM(LedgerNetQuantity), 0)
            FROM [inventory].[vw_InventoryReconciliation];
            """,
        )
        d_inv_cnt, d_inv_net = self._query_one(
            dw_conn,
            "SELECT COUNT(*), COALESCE(SUM(QuantityChange), 0) FROM [dw].[FactInventoryTransaction];",
        )
        add_check("RECON_SRC_INV_VIEW", "Source vw_InventoryReconciliation zero violations", "inventory.vw_InventoryReconciliation", 0, int(s_inv_unrec or 0))
        add_check("RECON_FACT_INV_CNT", "FactInventoryTransaction row count matches source", "dw.FactInventoryTransaction", int(s_inv_cnt), int(d_inv_cnt))
        add_check("RECON_FACT_INV_QTY", "FactInventoryTransaction net QuantityChange matches source", "dw.FactInventoryTransaction", Decimal(s_inv_net), Decimal(d_inv_net))

        # 4. logistics.vw_DeliveryReconciliation vs dw.FactDelivery
        s_dlv_unrec, s_dlv_disp, s_dlv_del, s_dlv_ret = self._query_one(
            src_conn,
            """
            SELECT
                SUM(CASE WHEN IsOverDispatched = 1 OR IsOverDelivered = 1 THEN 1 ELSE 0 END),
                COALESCE(SUM(CASE WHEN IsOrderDeleted = 0 AND IsOrderLineDeleted = 0 THEN DispatchedQty ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsOrderDeleted = 0 AND IsOrderLineDeleted = 0 THEN DeliveredQty ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN IsOrderDeleted = 0 AND IsOrderLineDeleted = 0 THEN ReturnedQty ELSE 0 END), 0)
            FROM [logistics].[vw_DeliveryReconciliation];
            """,
        )
        d_dlv_disp, d_dlv_del, d_dlv_ret = self._query_one(
            dw_conn,
            """
            SELECT
                COALESCE(SUM(DispatchedQuantity), 0),
                COALESCE(SUM(DeliveredQuantity), 0),
                COALESCE(SUM(ReturnedQuantity), 0)
            FROM [dw].[FactDelivery]
            WHERE IsDeliveryDeleted = 0 AND IsLineDeleted = 0 AND DeliveryStatus <> 'Cancelled';
            """,
        )
        add_check("RECON_SRC_DLV_VIEW", "Source vw_DeliveryReconciliation zero over-dispatch/delivery", "logistics.vw_DeliveryReconciliation", 0, int(s_dlv_unrec or 0))
        add_check("RECON_FACT_DLV_DISP", "FactDelivery DispatchedQuantity matches source", "dw.FactDelivery", Decimal(s_dlv_disp), Decimal(d_dlv_disp))
        add_check("RECON_FACT_DLV_DEL", "FactDelivery DeliveredQuantity matches source", "dw.FactDelivery", Decimal(s_dlv_del), Decimal(d_dlv_del))
        add_check("RECON_FACT_DLV_RET", "FactDelivery ReturnedQuantity matches source", "dw.FactDelivery", Decimal(s_dlv_ret), Decimal(d_dlv_ret))

        # 5. FactDelivery OTIF unknown-outcome transparency metrics
        tot_l, can_l, known_l, known_pass, unk_l = self._query_one(
            dw_conn,
            """
            SELECT
                COUNT(*),
                SUM(CASE WHEN DeliveryStatus = 'Cancelled' OR IsDeliveryDeleted = 1 OR IsLineDeleted = 1 THEN 1 ELSE 0 END),
                SUM(CASE WHEN IsOTIF IS NOT NULL THEN 1 ELSE 0 END),
                SUM(CASE WHEN IsOTIF = 1 THEN 1 ELSE 0 END),
                SUM(CASE WHEN IsOTIF IS NULL AND DeliveryStatus NOT IN ('Cancelled','Planned','Picking','Dispatched','InTransit')
                          AND IsDeliveryDeleted = 0 AND IsLineDeleted = 0 THEN 1 ELSE 0 END)
            FROM [dw].[FactDelivery];
            """,
        )
        otif_report = compute_otif_report(
            total_lines=int(tot_l or 0),
            cancelled_lines=int(can_l or 0),
            known_otif_lines=int(known_l or 0),
            known_otif_passed=int(known_pass or 0),
            unknown_otif_line_count=int(unk_l or 0),
        )

        failed = [c for c in checks if not c.passed]
        summary = ReconciliationSummary(
            batch_id=batch.batch_id,
            checks=checks,
            all_passed=len(failed) == 0,
            otif_report=otif_report,
        )
        self.logger.info(
            "Completed source-to-DW reconciliation.",
            step="RECONCILE",
            batch_id=batch.batch_id,
            checks_total=len(checks),
            checks_failed=len(failed),
            known_otif_lines=otif_report.known_otif_lines,
            unknown_otif_line_count=otif_report.unknown_otif_line_count,
            unknown_otif_pct=str(otif_report.unknown_otif_pct),
        )
        if failed:
            detail = "; ".join(f"{c.rule_code} (exp={c.expected_value}, act={c.actual_value})" for c in failed)
            raise DataQualityError(
                f"Reconciliation failed for BatchID={batch.batch_id}: {detail}",
                error_code=53005,
            )
        return summary
