"""Staging Data Quality validation, core disappearance detection, and structured quarantine."""

from __future__ import annotations

import json
from decimal import Decimal
import pyodbc
from pydantic import BaseModel, Field

from ..config import EtlSettings
from ..control.repository import ControlRepository
from ..db import drain_cursor
from ..exceptions import DataQualityError
from ..logging_config import CorrelatedLogger
from ..models import BatchRunRecord, DataQualityRecord, DqSeverity, QuarantineRecord


class CoreDisappearanceResult(BaseModel):
    dimension_name: str
    dw_active_count: int
    staged_count: int
    missing_count: int
    disappearance_pct: Decimal
    severity: DqSeverity
    passed: bool


class DqSummary(BaseModel):
    batch_id: int
    checks_run: int = 0
    checks_failed: int = 0
    quarantined_rows: int = 0
    core_disappearances: list[CoreDisappearanceResult] = Field(default_factory=list)
    blocking_failures: list[str] = Field(default_factory=list)


def classify_disappearance_severity(
    *,
    missing_count: int,
    dw_active_count: int,
    critical_pct_threshold: float = 5.0,
) -> tuple[Decimal, DqSeverity, bool]:
    """Classify core key disappearance: 0 -> Info/Pass, <=5% -> Warning/Pass, >5% -> Critical/Fail."""
    if dw_active_count <= 0 or missing_count <= 0:
        return Decimal("0.0000"), "Info", True
    pct = (Decimal(missing_count) * Decimal("100") / Decimal(dw_active_count)).quantize(Decimal("0.0001"))
    if pct > Decimal(str(critical_pct_threshold)):
        return pct, "Critical", False
    return pct, "Warning", True


_CORE_DISAPPEARANCE_SPECS: tuple[tuple[str, str, str, str, str, str], ...] = (
    # (dim_name, dw_table, dw_key_col, bk_col, stg_table, source_table)
    ("DimDistributionCentre", "[dw].[DimDistributionCentre]", "[DistributionCentreKey]", "[CentreCode]", "[stg].[DistributionCentre]", "core.DistributionCentre"),
    ("DimSupplier", "[dw].[DimSupplier]", "[SupplierKey]", "[SupplierCode]", "[stg].[Supplier]", "core.Supplier"),
    ("DimProduct", "[dw].[DimProduct]", "[ProductKey]", "[ProductCode]", "[stg].[Product]", "core.Product"),
    ("DimCustomer", "[dw].[DimCustomer]", "[CustomerKey]", "[CustomerCode]", "[stg].[Customer]", "core.Customer"),
    ("DimCarrier", "[dw].[DimCarrier]", "[CarrierKey]", "[CarrierCode]", "[stg].[Carrier]", "logistics.Carrier"),
)

_SCD2_DIMS = frozenset({"DimProduct", "DimCustomer"})

_STAGING_DUP_SPECS: tuple[tuple[str, str, str], ...] = (
    ("[stg].[DistributionCentre]", "[CentreCode]", "DQ_DUP_STG_DC"),
    ("[stg].[Supplier]", "[SupplierCode]", "DQ_DUP_STG_SUPPLIER"),
    ("[stg].[Product]", "[ProductCode]", "DQ_DUP_STG_PRODUCT"),
    ("[stg].[Customer]", "[CustomerCode]", "DQ_DUP_STG_CUSTOMER"),
    ("[stg].[Carrier]", "[CarrierCode]", "DQ_DUP_STG_CARRIER"),
    ("[stg].[SalesOrderLine]", "[SourceSystemCode], [SourceOrderLineID]", "DQ_DUP_STG_SOL"),
    ("[stg].[PurchaseOrderLine]", "[SourceSystemCode], [SourcePurchaseOrderLineID]", "DQ_DUP_STG_POL"),
    ("[stg].[PurchaseReceiptLine]", "[SourceSystemCode], [SourceReceiptLineID]", "DQ_DUP_STG_PRL"),
    ("[stg].[InventoryTransaction]", "[InventoryTransactionID]", "DQ_DUP_STG_INVTXN"),
    ("[stg].[DeliveryLine]", "[SourceSystemCode], [SourceDeliveryLineID]", "DQ_DUP_STG_DLVL"),
)

_BUSINESS_RULE_CHECKS: tuple[tuple[str, str, str, str], ...] = (
    (
        "DQ_SOL_QTY_POS",
        "SalesOrderLine OrderedQuantity > 0",
        "stg.SalesOrderLine",
        "SELECT COUNT(*) FROM [stg].[SalesOrderLine] WHERE [BatchID] = ? AND ([OrderedQuantity] IS NULL OR [OrderedQuantity] <= 0 OR [UnitPrice] < 0);",
    ),
    (
        "DQ_POL_QTY_POS",
        "PurchaseOrderLine OrderedQuantity > 0 and UnitCost >= 0",
        "stg.PurchaseOrderLine",
        "SELECT COUNT(*) FROM [stg].[PurchaseOrderLine] WHERE [BatchID] = ? AND ([OrderedQuantity] IS NULL OR [OrderedQuantity] <= 0 OR [UnitCost] < 0);",
    ),
    (
        "DQ_PRL_QTY_BALANCE",
        "PurchaseReceiptLine Received = Accepted + Rejected",
        "stg.PurchaseReceiptLine",
        "SELECT COUNT(*) FROM [stg].[PurchaseReceiptLine] WHERE [BatchID] = ? AND ([ReceivedQuantity] <> [AcceptedQuantity] + [RejectedQuantity] OR [ReceivedQuantity] < 0);",
    ),
    (
        "DQ_DLVL_OUTCOME_BALANCE",
        "DeliveryLine Delivered + Returned <= Dispatched",
        "stg.DeliveryLine",
        "SELECT COUNT(*) FROM [stg].[DeliveryLine] WHERE [BatchID] = ? AND (([DeliveredQuantity] + [ReturnedQuantity]) > [DispatchedQuantity] OR [DeliveredQuantity] < 0 OR [ReturnedQuantity] < 0);",
    ),
    (
        "DQ_INVTXN_REQUIRED",
        "InventoryTransaction required keys non-null",
        "stg.InventoryTransaction",
        "SELECT COUNT(*) FROM [stg].[InventoryTransaction] WHERE [BatchID] = ? AND ([InventoryTransactionID] IS NULL OR [PostingReference] IS NULL OR [QuantityChange] IS NULL);",
    ),
)


class StagingDqValidator:
    """Executes pre-load staging DQ, duplicate checks, business rules, and core disappearance checks."""

    def __init__(
        self,
        settings: EtlSettings,
        control_repo: ControlRepository,
        logger: CorrelatedLogger,
    ) -> None:
        self.settings = settings
        self.control_repo = control_repo
        self.logger = logger

    def _record_result(
        self,
        ctl_conn: pyodbc.Connection,
        *,
        batch_id: int,
        rule_code: str,
        rule_name: str,
        target_object: str,
        severity: DqSeverity,
        passed: bool,
        expected_value: str,
        actual_value: str,
        discrepancy_pct: Decimal | None = None,
        details: str | None = None,
    ) -> None:
        self.control_repo.record_dq_result(
            ctl_conn,
            DataQualityRecord(
                batch_id=batch_id,
                rule_code=rule_code,
                rule_name=rule_name,
                target_object=target_object,
                severity=severity,
                passed=passed,
                expected_value=expected_value,
                actual_value=actual_value,
                discrepancy_pct=discrepancy_pct,
                details=details,
            ),
        )

    def validate_batch(
        self,
        dw_conn: pyodbc.Connection,
        ctl_conn: pyodbc.Connection,
        *,
        batch: BatchRunRecord,
    ) -> DqSummary:
        summary = DqSummary(batch_id=batch.batch_id)
        cur = dw_conn.cursor()
        try:
            # 1. Duplicate natural-key checks across all 10 staging tables
            for stg_tbl, nk_expr, rule_code in _STAGING_DUP_SPECS:
                cur.execute(
                    f"""
                    SELECT COUNT(*) FROM (
                        SELECT {nk_expr}
                        FROM {stg_tbl}
                        WHERE [BatchID] = ?
                        GROUP BY {nk_expr}
                        HAVING COUNT(*) > 1
                    ) AS d;
                    """,
                    batch.batch_id,
                )
                dups = int(cur.fetchone()[0])
                drain_cursor(cur)
                passed = dups == 0
                summary.checks_run += 1
                if not passed:
                    summary.checks_failed += 1
                    summary.blocking_failures.append(f"{rule_code}: {dups} duplicate keys in {stg_tbl}")
                self._record_result(
                    ctl_conn,
                    batch_id=batch.batch_id,
                    rule_code=rule_code,
                    rule_name=f"Zero duplicate natural keys in {stg_tbl}",
                    target_object=stg_tbl.replace("[", "").replace("]", ""),
                    severity="Info" if passed else "Critical",
                    passed=passed,
                    expected_value="0",
                    actual_value=str(dups),
                )

            # 2. Domain & numeric business rules
            for rule_code, rule_name, target_obj, sql in _BUSINESS_RULE_CHECKS:
                cur.execute(sql, batch.batch_id)
                violations = int(cur.fetchone()[0])
                drain_cursor(cur)
                passed = violations == 0
                summary.checks_run += 1
                if not passed:
                    summary.checks_failed += 1
                    summary.blocking_failures.append(f"{rule_code}: {violations} violations in {target_obj}")
                self._record_result(
                    ctl_conn,
                    batch_id=batch.batch_id,
                    rule_code=rule_code,
                    rule_name=rule_name,
                    target_object=target_obj,
                    severity="Info" if passed else "Critical",
                    passed=passed,
                    expected_value="0",
                    actual_value=str(violations),
                )

            # 3. Core disappearance detection across all 5 FULL_HASH dimensions
            threshold = self.settings.pipeline.core_disappearance_critical_pct
            for dim_name, dw_tbl, key_col, bk_col, stg_tbl, src_tbl in _CORE_DISAPPEARANCE_SPECS:
                cur.execute(f"SELECT COUNT(*) FROM {stg_tbl} WHERE [BatchID] = ?;", batch.batch_id)
                staged_cnt = int(cur.fetchone()[0])
                drain_cursor(cur)

                current_filter = "AND [IsCurrent] = 1" if dim_name in _SCD2_DIMS else ""
                cur.execute(
                    f"SELECT COUNT(*) FROM {dw_tbl} WHERE {key_col} > 0 AND [IsInferred] = 0 {current_filter};"
                )
                dw_active_cnt = int(cur.fetchone()[0])
                drain_cursor(cur)

                # Guard against false disappearance on an empty/incomplete extract
                if dw_active_cnt > 0 and staged_cnt == 0:
                    summary.checks_run += 1
                    summary.checks_failed += 1
                    msg = f"DQ_INCOMPLETE_EXTRACT: {stg_tbl} has 0 staged rows while {dw_tbl} has {dw_active_cnt} active rows."
                    summary.blocking_failures.append(msg)
                    self._record_result(
                        ctl_conn,
                        batch_id=batch.batch_id,
                        rule_code=f"DQ_EMPTY_{dim_name.upper()[:25]}",
                        rule_name=f"Non-empty full extract guard for {dim_name}",
                        target_object=f"dw.{dim_name}",
                        severity="Critical",
                        passed=False,
                        expected_value=f">0 (DW has {dw_active_cnt})",
                        actual_value="0",
                        discrepancy_pct=Decimal("100.0000"),
                        details=msg,
                    )
                    continue

                if dw_active_cnt == 0:
                    # Initial load: no prior active DW keys to disappear
                    summary.core_disappearances.append(
                        CoreDisappearanceResult(
                            dimension_name=dim_name,
                            dw_active_count=0,
                            staged_count=staged_cnt,
                            missing_count=0,
                            disappearance_pct=Decimal("0.0000"),
                            severity="Info",
                            passed=True,
                        )
                    )
                    continue

                cur.execute(
                    f"""
                    SELECT d.{bk_col}
                    FROM {dw_tbl} AS d
                    WHERE d.{key_col} > 0
                      AND d.[IsInferred] = 0
                      {current_filter}
                      AND NOT EXISTS (
                          SELECT 1 FROM {stg_tbl} AS s
                          WHERE s.[BatchID] = ? AND s.{bk_col} = d.{bk_col}
                      );
                    """,
                    batch.batch_id,
                )
                missing_keys = [str(r[0]) for r in cur.fetchall()]
                drain_cursor(cur)

                pct, sev, passed = classify_disappearance_severity(
                    missing_count=len(missing_keys),
                    dw_active_count=dw_active_cnt,
                    critical_pct_threshold=threshold,
                )
                summary.checks_run += 1
                summary.core_disappearances.append(
                    CoreDisappearanceResult(
                        dimension_name=dim_name,
                        dw_active_count=dw_active_cnt,
                        staged_count=staged_cnt,
                        missing_count=len(missing_keys),
                        disappearance_pct=pct,
                        severity=sev,
                        passed=passed,
                    )
                )

                for mk in missing_keys:
                    self.control_repo.record_quarantine(
                        ctl_conn,
                        QuarantineRecord(
                            batch_id=batch.batch_id,
                            source_table=src_tbl,
                            business_key=mk,
                            issue_type="CoreDisappearance",
                            severity="Critical" if not passed else "Warning",
                            reason=f"Key '{mk}' absent from {stg_tbl} full extract ({pct}% missing; DW row preserved).",
                            payload_format="Json",
                            payload_json=json.dumps({"Dimension": dim_name, "BusinessKey": mk}),
                        ),
                    )
                    summary.quarantined_rows += 1

                if not passed:
                    summary.checks_failed += 1
                    summary.blocking_failures.append(
                        f"DQ_CORE_DISAPPEAR_{dim_name}: {len(missing_keys)}/{dw_active_cnt} ({pct}%) missing > {threshold}%"
                    )

                self._record_result(
                    ctl_conn,
                    batch_id=batch.batch_id,
                    rule_code=f"DQ_DISAPP_{dim_name.upper()[:25]}",
                    rule_name=f"Core disappearance threshold ({threshold}%) for {dim_name}",
                    target_object=f"dw.{dim_name}",
                    severity=sev,
                    passed=passed,
                    expected_value=f"<= {threshold}%",
                    actual_value=f"{len(missing_keys)}/{dw_active_cnt} ({pct}%)",
                    discrepancy_pct=pct,
                )
        finally:
            try:
                cur.close()
            except Exception:
                pass

        self.logger.info(
            "Completed staging DQ validation.",
            step="DQ",
            batch_id=batch.batch_id,
            checks_run=summary.checks_run,
            checks_failed=summary.checks_failed,
            quarantined_rows=summary.quarantined_rows,
        )

        if summary.blocking_failures:
            raise DataQualityError(
                f"Blocking DQ failure(s) for BatchID={batch.batch_id}: " + "; ".join(summary.blocking_failures),
                error_code=53005,
            )
        return summary
