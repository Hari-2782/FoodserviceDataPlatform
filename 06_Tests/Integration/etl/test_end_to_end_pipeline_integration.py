"""Live Phase 8B.6 end-to-end integration tests: full pipeline, DQ, recon, retry, and 7-day purge.

Targets DE_FOOD_SOURCE_DEV (read-only) -> DE_FOOD_DW_TEST + DE_FOOD_CONTROL_TEST ONLY.
"""

from __future__ import annotations

import subprocess
import sys
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.config import load_etl_settings
from src.etl.db import DatabaseConnectionManager, drain_cursor
from src.etl.exceptions import DataQualityError
from src.etl.extract.specs import ALL_STAGING_TARGETS
from src.etl.logging_config import configure_etl_logging
from src.etl.runner import EtlOrchestrator


def _reset_test_env(db_mgr: DatabaseConnectionManager) -> None:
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
def e2e_env():
    settings = load_etl_settings(env="test", auth_mode="windows")
    db_mgr = DatabaseConnectionManager(settings)
    logger = configure_etl_logging(env="test", enable_file=False)
    orchestrator = EtlOrchestrator(settings, db_mgr, logger)

    _reset_test_env(db_mgr)
    try:
        yield settings, db_mgr, orchestrator
    finally:
        _reset_test_env(db_mgr)


def test_full_end_to_end_pipeline_reconciliation_and_incremental_rerun(e2e_env):
    _, db_mgr, orch = e2e_env

    # 1. Dry-run writes nothing
    dry = orch.run_dry_run()
    assert dry.status == "DryRunSucceeded"
    assert dry.extraction is not None and dry.extraction.total_rows_extracted == 11993
    assert dry.extraction.total_rows_staged == 0

    # 2. Full initial run: Source -> Extract -> Stage -> DQ -> Dims -> Facts -> Reconcile -> Finalise
    res1 = orch.run_pipeline(trigger_source="Test")
    assert res1.status == "Succeeded"
    assert res1.batch_id is not None
    assert res1.finalisation is not None and res1.finalisation.watermarks_advanced == 14
    assert res1.reconciliation is not None and res1.reconciliation.all_passed is True
    assert len(res1.reconciliation.checks) == 19
    assert res1.reconciliation.otif_report is not None
    assert res1.reconciliation.otif_report.known_otif_lines == 2083
    assert res1.reconciliation.otif_report.unknown_otif_line_count == 434
    assert res1.reconciliation.otif_report.cancelled_lines == 90

    # 3. Incremental rerun (Batch 2): 0 new DW inserts/updates, all 14 watermarks advance cleanly
    res2 = orch.run_pipeline(trigger_source="Test")
    assert res2.status == "Succeeded"
    assert res2.batch_id != res1.batch_id
    assert res2.dimensions is not None and res2.dimensions.total_inserted == 0
    assert res2.facts is not None and res2.facts.total_inserted == 0 and res2.facts.total_updated == 0
    assert res2.reconciliation is not None and res2.reconciliation.all_passed is True


def test_injected_failure_retry_with_new_batch_id_and_reconciliation_mismatch(e2e_env):
    _, db_mgr, orch = e2e_env

    # 1. Injected Python exception after staging -> Batch 1 fails, 0 watermarks advance
    def inject_crash(batch_id: int) -> None:
        raise RuntimeError(f"Injected crash after staging for BatchID={batch_id}")

    with pytest.raises(RuntimeError, match="Injected crash"):
        orch.run_pipeline(trigger_source="Test", after_stage_hook=inject_crash)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("SELECT TOP 1 [BatchID], [Status], [StagingRetainedUntilUtc] FROM [ctl].[BatchRun] ORDER BY [BatchID] DESC;")
            failed_batch_id, failed_status, failed_ret = cur.fetchone()
            assert failed_status == "Failed" and failed_ret is None
            cur.execute("SELECT COUNT(*) FROM [ctl].[Watermark] WHERE [LastReconciledBatchID] IS NOT NULL;")
            assert int(cur.fetchone()[0]) == 0
        finally:
            cur.close()

    # 2. Retry using --retry-of <failed_batch_id> -> creates NEW BatchID and succeeds cleanly!
    retry_res = orch.run_pipeline(retry_of_batch_id=int(failed_batch_id))
    assert retry_res.status == "Succeeded"
    assert retry_res.batch_id is not None and retry_res.batch_id != int(failed_batch_id)

    # 3. Reconciliation mismatch test: delete 1 FactSales row right before reconciliation -> Critical fail, watermarks held!
    def sabotage_fact_sales(batch_id: int) -> None:
        with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
            cur = dw_conn.cursor()
            try:
                cur.execute("DELETE TOP (1) FROM [dw].[FactSales];")
                dw_conn.commit()
            finally:
                cur.close()

    with pytest.raises(DataQualityError, match="RECON_FACT_SALES_CNT"):
        orch.run_pipeline(trigger_source="Test", after_facts_hook=sabotage_fact_sales)

    # Confirm watermarks remained at retry_res.batch_id (NOT advanced by sabotaged batch)
    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) FROM [ctl].[Watermark] WHERE [LastReconciledBatchID] = ?;", retry_res.batch_id)
            assert int(cur.fetchone()[0]) == 14
        finally:
            cur.close()


def test_core_disappearance_critical_threshold_and_seven_day_purge_isolation(e2e_env):
    _, db_mgr, orch = e2e_env

    # Batch 1: clean baseline load (Succeeded)
    res1 = orch.run_pipeline(trigger_source="Test")
    assert res1.batch_id is not None

    # Batch 2: simulate >5% core disappearance on DimCarrier (delete 2 of 7 staged rows -> 28.57% > 5% -> Critical!)
    def drop_two_carriers(batch_id: int) -> None:
        with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
            cur = dw_conn.cursor()
            try:
                cur.execute("DELETE TOP (2) FROM [stg].[Carrier] WHERE [BatchID] = ?;", batch_id)
                dw_conn.commit()
            finally:
                cur.close()

    with pytest.raises(DataQualityError, match="DQ_CORE_DISAPPEAR_DimCarrier"):
        orch.run_pipeline(trigger_source="Test", after_stage_hook=drop_two_carriers)

    # Verify DW DimCarrier was NOT deleted (still 7 active + 2 sentinels = 9) and 2 keys quarantined!
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw_conn:
        cur = dw_conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) FROM [dw].[DimCarrier] WHERE [CarrierKey] > 0;")
            assert int(cur.fetchone()[0]) == 7
        finally:
            cur.close()

    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("SELECT TOP 1 [BatchID] FROM [ctl].[BatchRun] WHERE [Status] = 'Failed' ORDER BY [BatchID] DESC;")
            failed_b2 = int(cur.fetchone()[0])
            cur.execute("SELECT COUNT(*) FROM [ctl].[RejectQuarantine] WHERE [BatchID] = ? AND [IssueType] = 'CoreDisappearance';", failed_b2)
            assert int(cur.fetchone()[0]) == 2
        finally:
            cur.close()

    # 7-day purge isolation test:
    # - Fast-forward as_of_utc by +8 days so Succeeded Batch 1 is expired, while Failed Batch 2 must NEVER be purged!
    future_as_of = datetime.now(timezone.utc) + timedelta(days=8)

    # Dry-run purge reports Batch 1 candidate rows, deletes 0
    dry_purge = orch.purger.purge_expired_staging(as_of_utc=future_as_of, dry_run=True)
    assert [b.batch_id for b in dry_purge.eligible_batches] == [res1.batch_id]
    assert dry_purge.total_rows_candidate == 11993
    assert dry_purge.total_rows_deleted == 0

    # Real purge deletes ONLY Batch 1 staging rows; Failed Batch 2 staging rows remain intact!
    real_purge = orch.purger.purge_expired_staging(as_of_utc=future_as_of, dry_run=False)
    assert real_purge.total_rows_deleted == 11993

    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw_conn:
        cur = dw_conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) FROM [stg].[Product] WHERE [BatchID] = ?;", res1.batch_id)
            assert int(cur.fetchone()[0]) == 0
            cur.execute("SELECT COUNT(*) FROM [stg].[Product] WHERE [BatchID] = ?;", failed_b2)
            assert int(cur.fetchone()[0]) == 532  # Failed batch retained indefinitely!
        finally:
            cur.close()


def test_cli_runner_dry_run_live(e2e_env):
    proc = subprocess.run(
        [
            sys.executable,
            str(ETL_PYTHON_ROOT / "scripts" / "run_etl.py"),
            "--env",
            "test",
            "--dry-run",
        ],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, f"CLI stderr: {proc.stderr}"
    assert '"DryRunSucceeded"' in proc.stdout
    assert '"total_rows_extracted": 11993' in proc.stdout
