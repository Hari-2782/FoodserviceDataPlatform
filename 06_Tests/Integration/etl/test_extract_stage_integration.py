"""Live Phase 8B.3 integration tests: DE_FOOD_SOURCE_DEV (read-only) -> DE_FOOD_DW_TEST + DE_FOOD_CONTROL_TEST.

Never writes to DE_FOOD_SOURCE, DE_FOOD_SOURCE_DEV, DE_FOOD_DW, or DE_FOOD_CONTROL.
Always restores DE_FOOD_DW_TEST.stg.* and DE_FOOD_CONTROL_TEST.ctl.* on teardown.
"""

from __future__ import annotations

import sys
from datetime import timedelta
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
from src.etl.extract.specs import ALL_STAGING_TARGETS
from src.etl.logging_config import configure_etl_logging
from src.etl.models import BatchMetrics
from src.etl.stage.loader import StagingPipeline

EXPECTED_INITIAL_STAGING_COUNTS: dict[str, int] = {
    "DistributionCentre": 14,
    "Supplier": 61,
    "Product": 532,
    "Customer": 520,
    "Carrier": 7,
    "SalesOrderLine": 2607,
    "PurchaseOrderLine": 1042,
    "PurchaseReceiptLine": 1044,
    "InventoryTransaction": 3559,
    "DeliveryLine": 2607,
}

STAGING_NATURAL_KEY_EXPR: dict[str, str] = {
    "[stg].[DistributionCentre]": "[CentreCode]",
    "[stg].[Supplier]": "[SupplierCode]",
    "[stg].[Product]": "[ProductCode]",
    "[stg].[Customer]": "[CustomerCode]",
    "[stg].[Carrier]": "[CarrierCode]",
    "[stg].[SalesOrderLine]": "[SourceSystemCode], [SourceOrderLineID]",
    "[stg].[PurchaseOrderLine]": "[SourceSystemCode], [SourcePurchaseOrderLineID]",
    "[stg].[PurchaseReceiptLine]": "[SourceSystemCode], [SourceReceiptLineID]",
    "[stg].[InventoryTransaction]": "[InventoryTransactionID]",
    "[stg].[DeliveryLine]": "[SourceSystemCode], [SourceDeliveryLineID]",
}


def _reset_test_databases(db_mgr: DatabaseConnectionManager) -> None:
    with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
        cur = dw_conn.cursor()
        try:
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
                SET
                    [LastWatermarkUtc]      = NULL,
                    [LastSecondaryKey]      = NULL,
                    [LastReconciledBatchID] = NULL,
                    [ModifiedAtUtc]         = [CreatedAtUtc];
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
def stage_env():
    settings = load_etl_settings(env="test", auth_mode="windows")
    # Force multi-chunk extraction/staging even on small dataset
    settings.pipeline.chunk_size = 500
    assert settings.databases.source_database == "DE_FOOD_SOURCE_DEV"
    assert settings.databases.dw_database == "DE_FOOD_DW_TEST"
    assert settings.databases.control_database == "DE_FOOD_CONTROL_TEST"

    db_mgr = DatabaseConnectionManager(settings)
    repo = ControlRepository()
    logger = configure_etl_logging(env="test", enable_file=False)
    lifecycle = BatchLifecycleManager(settings, db_mgr, repo, logger)
    pipeline = StagingPipeline(settings, db_mgr, logger)

    _reset_test_databases(db_mgr)
    try:
        yield settings, db_mgr, repo, lifecycle, pipeline
    finally:
        _reset_test_databases(db_mgr)


def test_initial_extraction_staging_all_10_tables_and_14_watermarks(stage_env):
    _, db_mgr, repo, lifecycle, staging = stage_env

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        pl, batch1, wms1 = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            assert len(wms1) == 14
            summary = staging.extract_and_stage_all(batch=batch1, watermarks=wms1)
            assert summary.total_rows_extracted == sum(EXPECTED_INITIAL_STAGING_COUNTS.values())
            assert summary.total_rows_staged == summary.total_rows_extracted
            assert len(summary.watermark_updates) == 14

            by_name = {t.target_name: t for t in summary.targets}
            for name, expected_cnt in EXPECTED_INITIAL_STAGING_COUNTS.items():
                assert by_name[name].rows_extracted == expected_cnt
                assert by_name[name].rows_staged == expected_cnt

            # Verify multi-chunk writes actually occurred on InventoryTransaction (3559 / 500 = 8 chunks)
            assert by_name["InventoryTransaction"].chunks_written == 8

            outcome = lifecycle.finalise_batch_atomically(
                batch=batch1,
                metrics=BatchMetrics(
                    rows_extracted=summary.total_rows_extracted,
                    rows_staged=summary.total_rows_staged,
                ),
                watermark_updates=summary.watermark_updates,
            )
            assert outcome.status == "Succeeded"
            assert outcome.watermarks_advanced == 14
        finally:
            lifecycle.release_lock(lock_conn)

    # Verify zero duplicate natural keys inside Batch 1 across all 10 staging tables
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw_conn:
        cur = dw_conn.cursor()
        try:
            for spec in ALL_STAGING_TARGETS:
                cur.execute(
                    f"SELECT COUNT(*) FROM {spec.staging_table} WHERE [BatchID] = ?;",
                    batch1.batch_id,
                )
                assert cur.fetchone()[0] == EXPECTED_INITIAL_STAGING_COUNTS[spec.name]

                nk = STAGING_NATURAL_KEY_EXPR[spec.staging_table]
                cur.execute(
                    f"""
                    SELECT COUNT(*) FROM (
                        SELECT {nk}
                        FROM {spec.staging_table}
                        WHERE [BatchID] = ?
                        GROUP BY {nk}
                        HAVING COUNT(*) > 1
                    ) AS dups;
                    """,
                    batch1.batch_id,
                )
                assert cur.fetchone()[0] == 0, f"Duplicate natural keys found in {spec.staging_table}"
        finally:
            cur.close()

    # Run incremental Batch 2: verify MONOTONIC_PK extracts 0, Batch 1 rows preserved (no TRUNCATE),
    # and zero-lookback COMPOSITE_TS_PK extracts 0 rows
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch2, wms2 = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            assert all(w.last_reconciled_batch_id == batch1.batch_id for w in wms2)
            # Test zero-lookback exact boundary on all COMPOSITE_TS_PK watermarks
            zero_lb_wms = [w.model_copy(update={"lookback_seconds": 0}) for w in wms2]
            summary2 = staging.extract_and_stage_all(batch=batch2, watermarks=zero_lb_wms)
            by_name2 = {t.target_name: t for t in summary2.targets}

            # FULL_HASH re-extracts all 5 core/carrier tables; incremental tables extract 0
            assert by_name2["DistributionCentre"].rows_staged == 14
            assert by_name2["Product"].rows_staged == 532
            assert by_name2["InventoryTransaction"].rows_staged == 0
            assert by_name2["SalesOrderLine"].rows_staged == 0
            assert by_name2["PurchaseOrderLine"].rows_staged == 0
            assert by_name2["PurchaseReceiptLine"].rows_staged == 0
            assert by_name2["DeliveryLine"].rows_staged == 0

            # All 14 watermarks still carry forward cleanly without regression
            assert len(summary2.watermark_updates) == 14
            outcome2 = lifecycle.finalise_batch_atomically(
                batch=batch2,
                metrics=BatchMetrics(
                    rows_extracted=summary2.total_rows_extracted,
                    rows_staged=summary2.total_rows_staged,
                ),
                watermark_updates=summary2.watermark_updates,
            )
            assert outcome2.status == "Succeeded"
            assert outcome2.watermarks_advanced == 14
        finally:
            lifecycle.release_lock(lock_conn)

    # Confirm Batch 1 staging rows were NOT truncated by Batch 2
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw_conn:
        cur = dw_conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) FROM [stg].[Product] WHERE [BatchID] = ?;", batch1.batch_id)
            assert cur.fetchone()[0] == 532
            cur.execute("SELECT COUNT(*) FROM [stg].[Product] WHERE [BatchID] = ?;", batch2.batch_id)
            assert cur.fetchone()[0] == 532
        finally:
            cur.close()


def test_header_to_line_propagation_live_against_source_dev(stage_env):
    """Set DeliveryLine watermark at global max (0 lines match) while Delivery header watermark is older.

    Proves changed Delivery header propagates and extracts all its DeliveryLine children.
    """
    _, db_mgr, repo, lifecycle, staging = stage_env
    dlv_spec = next(s for s in ALL_STAGING_TARGETS if s.name == "DeliveryLine")

    # Query actual max (ModifiedAtUtc, PK) from DE_FOOD_SOURCE_DEV read-only
    with db_mgr.connect("source", allow_write=False, autocommit=True) as src_conn:
        cur = src_conn.cursor()
        try:
            cur.execute("SELECT TOP 1 ModifiedAtUtc, DeliveryID FROM logistics.Delivery ORDER BY ModifiedAtUtc DESC, DeliveryID DESC;")
            max_hdr_ts, max_hdr_id = cur.fetchone()
            cur.execute("SELECT TOP 1 ModifiedAtUtc, DeliveryLineID FROM logistics.DeliveryLine ORDER BY ModifiedAtUtc DESC, DeliveryLineID DESC;")
            max_line_ts, max_line_id = cur.fetchone()
            cur.execute("SELECT COUNT(*) FROM logistics.DeliveryLine WHERE DeliveryID = ?;", max_hdr_id)
            expected_lines_for_hdr = int(cur.fetchone()[0])
            assert expected_lines_for_hdr > 0
        finally:
            cur.close()

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch, wms = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            wm_by_key = {(w.source_schema, w.source_table): w for w in wms}
            # Header watermark sits 1 millisecond before max_hdr_ts -> matches max_hdr_id
            wm_by_key[("logistics", "Delivery")] = wm_by_key[("logistics", "Delivery")].model_copy(
                update={
                    "last_watermark_utc": max_hdr_ts - timedelta(milliseconds=1),
                    "last_secondary_key": 0,
                    "lookback_seconds": 0,
                }
            )
            # Line watermark sits AT global max -> 0 lines match the line predicate directly!
            wm_by_key[("logistics", "DeliveryLine")] = wm_by_key[("logistics", "DeliveryLine")].model_copy(
                update={
                    "last_watermark_utc": max_line_ts,
                    "last_secondary_key": int(max_line_id),
                    "lookback_seconds": 0,
                }
            )

            with db_mgr.connect("source", allow_write=False, autocommit=True) as src_conn:
                with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
                    metrics, updates = staging.extract_and_stage_target(
                        src_conn=src_conn,
                        dw_conn=dw_conn,
                        batch=batch,
                        spec=dlv_spec,
                        wm_by_key=wm_by_key,
                    )
            assert metrics.rows_extracted >= expected_lines_for_hdr
            assert metrics.rows_staged == metrics.rows_extracted
            assert len(updates) == 2  # Both Delivery header WM and DeliveryLine WM updated
        finally:
            lifecycle.release_lock(lock_conn)


def test_dry_run_extracts_counts_without_writing_staging(stage_env):
    _, db_mgr, _, lifecycle, staging = stage_env

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch, wms = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            summary = staging.extract_and_stage_all(batch=batch, watermarks=wms, dry_run=True)
            assert summary.total_rows_extracted == sum(EXPECTED_INITIAL_STAGING_COUNTS.values())
            assert summary.total_rows_staged == 0
        finally:
            lifecycle.release_lock(lock_conn)

    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw_conn:
        cur = dw_conn.cursor()
        try:
            for spec in ALL_STAGING_TARGETS:
                cur.execute(f"SELECT COUNT(*) FROM {spec.staging_table};")
                assert cur.fetchone()[0] == 0
        finally:
            cur.close()
