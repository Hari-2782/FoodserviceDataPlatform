"""Live Phase 8B.5 integration tests: Stage -> Dims -> All 5 Facts -> Source Reconciliation on TEST DBs.

Targets DE_FOOD_SOURCE_DEV (read-only) -> DE_FOOD_DW_TEST + DE_FOOD_CONTROL_TEST ONLY.
"""

from __future__ import annotations

import sys
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.batch import BatchLifecycleManager
from src.etl.config import load_etl_settings
from src.etl.control.repository import ControlRepository
from src.etl.db import DatabaseConnectionManager, drain_cursor
from src.etl.dimensions.loader import DimensionPipeline
from src.etl.extract.hashing import compute_row_hash
from src.etl.extract.specs import ALL_STAGING_TARGETS
from src.etl.facts.loader import FactPipeline
from src.etl.logging_config import configure_etl_logging
from src.etl.models import BatchMetrics
from src.etl.stage.loader import StagingPipeline

EXPECTED_FACT_COUNTS: dict[str, int] = {
    "FactPurchase": 1042,
    "FactPurchaseReceipt": 1044,
    "FactSales": 2607,
    "FactDelivery": 2607,
    "FactInventoryTransaction": 3559,
}


def _reset_all_test_dbs(db_mgr: DatabaseConnectionManager) -> None:
    with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
        cur = dw_conn.cursor()
        try:
            for fact in (
                "[dw].[FactDelivery]",
                "[dw].[FactInventoryTransaction]",
                "[dw].[FactSales]",
                "[dw].[FactPurchaseReceipt]",
                "[dw].[FactPurchase]",
            ):
                cur.execute(f"DELETE FROM {fact};")
                drain_cursor(cur)
            for dim, key_col in [
                ("[dw].[DimDistributionCentre]", "[DistributionCentreKey]"),
                ("[dw].[DimSupplier]", "[SupplierKey]"),
                ("[dw].[DimCarrier]", "[CarrierKey]"),
                ("[dw].[DimProduct]", "[ProductKey]"),
                ("[dw].[DimCustomer]", "[CustomerKey]"),
            ]:
                cur.execute(f"DELETE FROM {dim} WHERE {key_col} > 0;")
                drain_cursor(cur)
            for spec in ALL_STAGING_TARGETS:
                cur.execute(f"DELETE FROM {spec.staging_table};")
                drain_cursor(cur)
            dw_conn.commit()
        finally:
            cur.close()

    with db_mgr.connect("control", allow_write=True, autocommit=False) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute(
                """
                UPDATE [ctl].[Watermark]
                SET [LastWatermarkUtc] = NULL, [LastSecondaryKey] = NULL,
                    [LastReconciledBatchID] = NULL, [ModifiedAtUtc] = [CreatedAtUtc];
                """
            )
            drain_cursor(cur)
            cur.execute("DELETE FROM [ctl].[RejectQuarantine];")
            drain_cursor(cur)
            cur.execute("DELETE FROM [ctl].[DataQualityResult];")
            drain_cursor(cur)
            cur.execute("DELETE FROM [ctl].[BatchRun];")
            drain_cursor(cur)
            ctl_conn.commit()
        finally:
            cur.close()


@pytest.fixture()
def fact_env():
    settings = load_etl_settings(env="test", auth_mode="windows")
    db_mgr = DatabaseConnectionManager(settings)
    repo = ControlRepository()
    logger = configure_etl_logging(env="test", enable_file=False)
    lifecycle = BatchLifecycleManager(settings, db_mgr, repo, logger)
    staging = StagingPipeline(settings, db_mgr, logger)
    dims = DimensionPipeline(settings, db_mgr, logger)
    facts = FactPipeline(settings, db_mgr, repo, logger)

    _reset_all_test_dbs(db_mgr)
    try:
        yield settings, db_mgr, repo, lifecycle, staging, dims, facts
    finally:
        _reset_all_test_dbs(db_mgr)


def test_end_to_end_stage_dims_facts_and_full_source_reconciliation(fact_env):
    _, db_mgr, _, lifecycle, staging, dims, facts = fact_env

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch1, wms1 = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            stg_sum = staging.extract_and_stage_all(batch=batch1, watermarks=wms1)
            dim_sum = dims.load_all_dimensions(batch=batch1)
            fact_sum = facts.load_all_facts(batch=batch1)

            by_fact = {m.fact_name: m for m in fact_sum.facts}
            for fname, expected in EXPECTED_FACT_COUNTS.items():
                assert by_fact[fname].rows_inserted == expected
                assert by_fact[fname].rows_updated == 0
                assert by_fact[fname].rows_quarantined == 0

            # Idempotency: re-running load_all_facts on same BatchID yields 0 inserts & 0 updates
            fact_sum_rerun = facts.load_all_facts(batch=batch1)
            assert fact_sum_rerun.total_inserted == 0
            assert fact_sum_rerun.total_updated == 0

            outcome = lifecycle.finalise_batch_atomically(
                batch=batch1,
                metrics=BatchMetrics(
                    rows_extracted=stg_sum.total_rows_extracted,
                    rows_staged=stg_sum.total_rows_staged,
                    rows_inserted=dim_sum.total_inserted + fact_sum.total_inserted,
                    rows_updated=dim_sum.total_updated + fact_sum.total_updated,
                ),
                watermark_updates=stg_sum.watermark_updates,
            )
            assert outcome.status == "Succeeded" and outcome.watermarks_advanced == 14
        finally:
            lifecycle.release_lock(lock_conn)

    # Full Source-vs-DW monetary, quantity, and FactDelivery KPI reconciliation
    with db_mgr.connect("source", allow_write=False, autocommit=True) as src_conn:
        scur = src_conn.cursor()
        try:
            scur.execute("SELECT SUM(NetLineTotal) FROM sales.SalesOrderLine;")
            src_sales_net = Decimal(scur.fetchone()[0])
            scur.execute("SELECT SUM(TaxTotalAmount) FROM sales.SalesOrder;")
            src_sales_tax = Decimal(scur.fetchone()[0])
            scur.execute("SELECT SUM(NetLineTotal) FROM procurement.PurchaseOrderLine;")
            src_po_net = Decimal(scur.fetchone()[0])
            scur.execute("SELECT SUM(TaxTotalAmount) FROM procurement.PurchaseOrder;")
            src_po_tax = Decimal(scur.fetchone()[0])
            scur.execute("SELECT SUM(AcceptedQuantity) FROM procurement.PurchaseReceiptLine;")
            src_pr_acc = Decimal(scur.fetchone()[0])
            scur.execute("SELECT SUM(QuantityChange) FROM inventory.InventoryTransaction;")
            src_inv_qty = Decimal(scur.fetchone()[0])
        finally:
            scur.close()

    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw_conn:
        dcur = dw_conn.cursor()
        try:
            dcur.execute("SELECT SUM(NetLineTotal), SUM(AllocatedTaxAmount) FROM dw.FactSales;")
            dw_sales_net, dw_sales_tax = dcur.fetchone()
            assert Decimal(dw_sales_net) == src_sales_net
            assert Decimal(dw_sales_tax) == src_sales_tax

            dcur.execute("SELECT SUM(NetLineTotal), SUM(AllocatedTaxAmount) FROM dw.FactPurchase;")
            dw_po_net, dw_po_tax = dcur.fetchone()
            assert Decimal(dw_po_net) == src_po_net
            assert Decimal(dw_po_tax) == src_po_tax

            dcur.execute("SELECT SUM(AcceptedQuantity) FROM dw.FactPurchaseReceipt;")
            assert Decimal(dcur.fetchone()[0]) == src_pr_acc

            dcur.execute("SELECT SUM(QuantityChange) FROM dw.FactInventoryTransaction;")
            assert Decimal(dcur.fetchone()[0]) == src_inv_qty

            # Zero Unknown (-1) dimension keys across all 5 facts
            dcur.execute(
                """
                SELECT
                    (SELECT COUNT(*) FROM dw.FactSales WHERE CustomerKey = -1 OR ProductKey = -1 OR DistributionCentreKey = -1)
                  + (SELECT COUNT(*) FROM dw.FactPurchase WHERE SupplierKey = -1 OR ProductKey = -1 OR DistributionCentreKey = -1)
                  + (SELECT COUNT(*) FROM dw.FactPurchaseReceipt WHERE SupplierKey = -1 OR ProductKey = -1 OR DistributionCentreKey = -1)
                  + (SELECT COUNT(*) FROM dw.FactDelivery WHERE CustomerKey = -1 OR ProductKey = -1 OR DistributionCentreKey = -1 OR CarrierKey = -1)
                  + (SELECT COUNT(*) FROM dw.FactInventoryTransaction WHERE ProductKey = -1 OR DistributionCentreKey = -1);
                """
            )
            assert int(dcur.fetchone()[0]) == 0

            # Exact FactDelivery KPI breakdown matching ETL_DESIGN.md Section 7 Item 9
            dcur.execute(
                """
                SELECT
                    SUM(CASE WHEN IsOTIF IS NOT NULL THEN 1 ELSE 0 END) AS KnownOtif,
                    SUM(CASE WHEN IsOTIF IS NULL AND DeliveryStatus = 'PartiallyDelivered' AND IsInFull = 1 THEN 1 ELSE 0 END) AS UnknownOtifPartialInFull,
                    SUM(CASE WHEN DeliveryStatus = 'Cancelled' AND ShortQuantity = 0 AND IsOTIF IS NULL AND IsInFull IS NULL AND IsDeliveredOnTime IS NULL THEN 1 ELSE 0 END) AS CancelledClean,
                    SUM(CASE WHEN DeliveryStatus = 'PartiallyDelivered' AND IsInFull = 0 AND IsOTIF = 0 THEN 1 ELSE 0 END) AS PartialShortFail
                FROM dw.FactDelivery;
                """
            )
            known_otif, unknown_partial, cancelled_clean, partial_short = [int(x) for x in dcur.fetchone()]
            assert known_otif == 2083
            assert unknown_partial == 434
            assert cancelled_clean == 90
            assert partial_short == 111
        finally:
            dcur.close()


def test_fact_delivery_nullable_short_qty_and_failed_quarantine_live(fact_env):
    _, db_mgr, _, lifecycle, staging, dims, facts = fact_env

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch1, wms1 = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            staging.extract_and_stage_all(batch=batch1, watermarks=wms1)
            dims.load_all_dimensions(batch=batch1)

            with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
                cur = dw_conn.cursor()
                try:
                    # Clone metadata of a real staged delivery line to build two controlled edge-case rows
                    cur.execute(
                        """
                        SELECT TOP 1 [CustomerCode], [ProductCode], [FulfillingCentreCode], [CarrierCode], [OrderDate], [PlannedDeliveryDate]
                        FROM [stg].[DeliveryLine]
                        WHERE [BatchID] = ?;
                        """,
                        batch1.batch_id,
                    )
                    cust_c, prod_c, dc_c, car_c, ord_d, plan_d = cur.fetchone()
                    h_disp = compute_row_hash(["SYN-NONFINAL-1"])
                    h_bad = compute_row_hash(["SYN-BAD-FAIL-1"])

                    # 1. Non-final Dispatched row -> ShortQuantity MUST be NULL, KPIs NULL
                    cur.execute(
                        """
                        INSERT INTO [stg].[DeliveryLine]
                        (
                            [BatchID], [SourceDatabase], [SourceSystemCode], [DeliveryID], [DeliveryLineID],
                            [DeliveryNumber], [SalesOrderID], [SalesOrderLineID], [OrderNumber], [SourceDeliveryLineID], [LineNumber],
                            [CustomerCode], [ProductCode], [FulfillingCentreCode], [CarrierCode],
                            [OrderDate], [PlannedDeliveryDate], [DispatchedAtUtc], [DeliveredAtUtc],
                            [DeliveryStatus], [PlannedQuantity], [DispatchedQuantity], [DeliveredQuantity], [ReturnedQuantity],
                            [IsDeliveryDeleted], [IsLineDeleted], [SourceModifiedAtUtc], [RowHash]
                        )
                        VALUES (?, 'DE_FOOD_SOURCE_DEV', 'TEST', 999901, 999901, 'DLV-NF-1', 1, 1, 'SO-1', 'SYN-NONFINAL-1', 1,
                                ?, ?, ?, ?, ?, ?, ?, NULL, 'Dispatched', 5.000, 5.000, 0.000, 0.000, 0, 0, ?, ?);
                        """,
                        batch1.batch_id, cust_c, prod_c, dc_c, car_c, ord_d, plan_d,
                        datetime(2026, 12, 30, 8, 0, 0), datetime(2026, 12, 30, 8, 0, 0), h_disp,
                    )
                    # 2. Invalid Failed row with DeliveredQuantity = 1.000 and DeliveredAtUtc IS NULL -> MUST be quarantined!
                    cur.execute(
                        """
                        INSERT INTO [stg].[DeliveryLine]
                        (
                            [BatchID], [SourceDatabase], [SourceSystemCode], [DeliveryID], [DeliveryLineID],
                            [DeliveryNumber], [SalesOrderID], [SalesOrderLineID], [OrderNumber], [SourceDeliveryLineID], [LineNumber],
                            [CustomerCode], [ProductCode], [FulfillingCentreCode], [CarrierCode],
                            [OrderDate], [PlannedDeliveryDate], [DispatchedAtUtc], [DeliveredAtUtc],
                            [DeliveryStatus], [FailureReason], [PlannedQuantity], [DispatchedQuantity], [DeliveredQuantity], [ReturnedQuantity],
                            [IsDeliveryDeleted], [IsLineDeleted], [SourceModifiedAtUtc], [RowHash]
                        )
                        VALUES (?, 'DE_FOOD_SOURCE_DEV', 'TEST', 999902, 999902, 'DLV-BAD-1', 1, 1, 'SO-1', 'SYN-BAD-FAIL-1', 1,
                                ?, ?, ?, ?, ?, ?, ?, NULL, 'Failed', 'Bad data', 5.000, 5.000, 1.000, 0.000, 0, 0, ?, ?);
                        """,
                        batch1.batch_id, cust_c, prod_c, dc_c, car_c, ord_d, plan_d,
                        datetime(2026, 12, 30, 8, 0, 0), datetime(2026, 12, 30, 8, 0, 0), h_bad,
                    )
                    dw_conn.commit()
                finally:
                    cur.close()

                m = facts.load_fact_delivery(dw_conn, lock_conn, batch=batch1)
                assert m.rows_quarantined == 1
                assert m.rows_inserted == 2608  # 2607 real + 1 Dispatched; bad Failed excluded!

                cur = dw_conn.cursor()
                try:
                    cur.execute(
                        "SELECT [ShortQuantity], [IsDeliveredOnTime], [IsInFull], [IsOTIF] FROM [dw].[FactDelivery] WHERE [SourceDeliveryLineID] = 'SYN-NONFINAL-1';"
                    )
                    assert tuple(cur.fetchone()) == (None, None, None, None)

                    cur.execute(
                        "SELECT COUNT(*) FROM [dw].[FactDelivery] WHERE [SourceDeliveryLineID] = 'SYN-BAD-FAIL-1';"
                    )
                    assert int(cur.fetchone()[0]) == 0
                finally:
                    cur.close()

            # Verify quarantine record persisted in DE_FOOD_CONTROL_TEST.ctl.RejectQuarantine
            ccur = lock_conn.cursor()
            try:
                ccur.execute(
                    "SELECT [IssueType], [Severity], [BusinessKey] FROM [ctl].[RejectQuarantine] WHERE [BatchID] = ?;",
                    batch1.batch_id,
                )
                qrow = ccur.fetchone()
                assert qrow is not None and qrow[0] == "DqViolation" and qrow[1] == "Error" and qrow[2] == "SYN-BAD-FAIL-1"
            finally:
                ccur.close()
        finally:
            lifecycle.release_lock(lock_conn)
