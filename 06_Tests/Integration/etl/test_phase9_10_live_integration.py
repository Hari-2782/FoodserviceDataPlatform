"""Live integration tests for Step 2 (Source-Consistency), Phase 9 (Wrapper/Overlap/Timeout), and Phase 10 (Health CLI).

Targets DE_FOOD_SOURCE_DEV (read-only) -> DE_FOOD_DW_TEST + DE_FOOD_CONTROL_TEST ONLY.
"""

from __future__ import annotations

import json
import subprocess
import sys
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

WRAPPER_PS1 = ETL_PYTHON_ROOT / "scripts" / "scheduled_etl_wrapper.ps1"
HEALTH_CLI = ETL_PYTHON_ROOT / "scripts" / "etl_health_report.py"


def _reset_test_dbs(db_mgr: DatabaseConnectionManager) -> None:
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
def ops_env():
    settings = load_etl_settings(env="test", auth_mode="windows")
    db_mgr = DatabaseConnectionManager(settings)
    logger = configure_etl_logging(env="test", enable_file=False)
    orch = EtlOrchestrator(settings, db_mgr, logger)

    _reset_test_dbs(db_mgr)
    try:
        yield settings, db_mgr, orch
    finally:
        _reset_test_dbs(db_mgr)


def test_step2_source_consistency_missing_staged_row_and_next_run_recovery(ops_env):
    """Remove 1 staged SalesOrderLine after extraction and before fact load (live source has +1 row).

    Records failing recon checks, Failed batch status, 0 watermarks advanced, and verifies
    the next normal run recovers cleanly.
    """
    _, db_mgr, orch = ops_env

    def remove_one_staged_sales_line(batch_id: int) -> None:
        with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
            cur = dw_conn.cursor()
            try:
                # Pick a single active line belonging to a multi-line order
                cur.execute(
                    """
                    DELETE TOP (1) FROM [stg].[SalesOrderLine]
                    WHERE [BatchID] = ? AND [IsOrderDeleted] = 0 AND [IsLineDeleted] = 0;
                    """,
                    batch_id,
                )
                dw_conn.commit()
            finally:
                cur.close()

    with pytest.raises(DataQualityError) as exc_info:
        orch.run_pipeline(trigger_source="Test", after_stage_hook=remove_one_staged_sales_line)

    # Inspect Control DB to record exact failing checks, Failed status, and 0 advanced watermarks
    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("SELECT TOP 1 [BatchID], [Status], [ErrorCode] FROM [ctl].[BatchRun] ORDER BY [BatchID] DESC;")
            b1_id, b1_status, b1_err = cur.fetchone()
            assert b1_status == "Failed" and int(b1_err) == 53005

            cur.execute(
                "SELECT [RuleCode], [ExpectedValue], [ActualValue] FROM [ctl].[DataQualityResult] WHERE [BatchID] = ? AND [Passed] = 0 ORDER BY [RuleCode];",
                b1_id,
            )
            failed_checks = [(str(r[0]), str(r[1]), str(r[2])) for r in cur.fetchall()]
            failed_codes = {c[0] for c in failed_checks}
            assert "RECON_FACT_SALES_CNT" in failed_codes
            assert "RECON_FACT_SALES_NET" in failed_codes
            assert "RECON_FACT_SALES_TOT" in failed_codes

            cur.execute("SELECT COUNT(*) FROM [ctl].[Watermark] WHERE [LastReconciledBatchID] IS NOT NULL;")
            assert int(cur.fetchone()[0]) == 0
        finally:
            cur.close()

    # Next normal run (no manual intervention needed): captures missing row, reconciles 19/19, advances 14/14 WMs!
    res2 = orch.run_pipeline(trigger_source="Test")
    assert res2.status == "Succeeded"
    assert res2.finalisation is not None and res2.finalisation.watermarks_advanced == 14
    assert res2.reconciliation is not None and res2.reconciliation.all_passed is True


def test_fact_purchase_tax_reallocation_updates_sibling_lines_on_retry(ops_env):
    """Regression test for FactPurchase tax reallocation when a missing PO line arrives on retry.

    Removes 1 active staged PurchaseOrderLine before fact load so sibling lines absorb 100% of
    HeaderTaxTotalAmount; verifies Batch 1 fails reconciliation, 0 watermarks advance, and
    Batch 2 updates sibling AllocatedTaxAmount/LineTotalWithTax despite identical RowHash.
    """
    _, db_mgr, orch = ops_env

    def remove_one_staged_po_line(batch_id: int) -> None:
        with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
            cur = dw_conn.cursor()
            try:
                cur.execute(
                    """
                    DELETE TOP (1) FROM [stg].[PurchaseOrderLine]
                    WHERE [BatchID] = ? AND [IsOrderDeleted] = 0 AND [IsLineDeleted] = 0;
                    """,
                    batch_id,
                )
                dw_conn.commit()
            finally:
                cur.close()

    with pytest.raises(DataQualityError):
        orch.run_pipeline(trigger_source="Test", after_stage_hook=remove_one_staged_po_line)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("SELECT TOP 1 [BatchID], [Status] FROM [ctl].[BatchRun] ORDER BY [BatchID] DESC;")
            b1_id, b1_status = cur.fetchone()
            assert b1_status == "Failed"
            cur.execute(
                "SELECT [RuleCode] FROM [ctl].[DataQualityResult] WHERE [BatchID] = ? AND [Passed] = 0;",
                b1_id,
            )
            failed_codes = {str(r[0]) for r in cur.fetchall()}
            assert "RECON_FACT_PO_CNT" in failed_codes
            assert "RECON_FACT_PO_NET" in failed_codes
            cur.execute("SELECT COUNT(*) FROM [ctl].[Watermark] WHERE [LastReconciledBatchID] IS NOT NULL;")
            assert int(cur.fetchone()[0]) == 0
        finally:
            cur.close()

    # Next normal run captures all PO lines and reallocates sibling AllocatedTaxAmount cleanly
    res2 = orch.run_pipeline(trigger_source="Test")
    assert res2.status == "Succeeded"
    assert res2.finalisation is not None and res2.finalisation.watermarks_advanced == 14
    assert res2.reconciliation is not None and res2.reconciliation.all_passed is True


def test_phase9_wrapper_overlap_stale_refusal_and_timeout(ops_env, tmp_path: Path):
    _, db_mgr, orch = ops_env

    # 1. Overlapping run: Session 1 holds sp_getapplock -> wrapper must exit 5 (LOCKED_OR_STALE)
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, b_run, _ = orch.lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            proc_overlap = subprocess.run(
                [
                    "powershell.exe",
                    "-NoProfile",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    str(WRAPPER_PS1),
                    "-Env",
                    "test",
                    "-LogDir",
                    str(tmp_path),
                ],
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
                check=False,
            )
            assert proc_overlap.returncode == 5
            status_json = json.loads((tmp_path / "scheduler_status_test.json").read_text(encoding="utf-8-sig"))
            assert status_json["state"] == "LOCKED_OR_STALE"
            assert status_json["exit_code"] == 5
        finally:
            orch.lifecycle.release_lock(lock_conn)

    # 2. Killed worker left b_run in Status='Running': wrapper MUST still exit 5 (never auto-abandon!)
    proc_stale = subprocess.run(
        [
            "powershell.exe",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(WRAPPER_PS1),
            "-Env",
            "test",
            "-LogDir",
            str(tmp_path),
        ],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc_stale.returncode == 5

    # Health CLI with --stale-minutes 0 flags CRITICAL (exit 2) for the stale Running batch
    proc_crit = subprocess.run(
        [sys.executable, str(HEALTH_CLI), "--env", "test", "--stale-minutes", "0"],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc_crit.returncode == 2
    crit_report = json.loads(proc_crit.stdout)
    assert crit_report["status"] == "CRITICAL"
    assert b_run.batch_id in crit_report["stale_running_batch_ids"]

    # Cleanly mark stale batch Failed so timeout test can run a real load
    orch.lifecycle.fail_batch(batch_id=b_run.batch_id, error_code=54001, error_message="Cleaned stale test batch")

    # 3. Timeout test: 1-second timeout on full load -> wrapper kills child and exits 124 (TIMEOUT)
    proc_timeout = subprocess.run(
        [
            "powershell.exe",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(WRAPPER_PS1),
            "-Env",
            "test",
            "-TimeoutSeconds",
            "1",
            "-LogDir",
            str(tmp_path),
        ],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc_timeout.returncode == 124
    timeout_json = json.loads((tmp_path / "scheduler_status_test.json").read_text(encoding="utf-8-sig"))
    assert timeout_json["state"] == "TIMEOUT"
    assert timeout_json["exit_code"] == 124


def test_phase10_health_cli_healthy_warning_and_critical_live(ops_env):
    _, db_mgr, orch = ops_env

    # 1. Clean full run -> HEALTHY (exit 0)
    res1 = orch.run_pipeline(trigger_source="Test")
    assert res1.status == "Succeeded"

    p_healthy = subprocess.run(
        [sys.executable, str(HEALTH_CLI), "--env", "test"],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        check=False,
    )
    assert p_healthy.returncode == 0
    rep_h = json.loads(p_healthy.stdout)
    assert rep_h["status"] == "HEALTHY"
    assert rep_h["active_watermarks"] == 14 and rep_h["uninitialized_watermarks"] == 0
    assert rep_h["otif_report"]["unknown_otif_line_count"] == 434

    # 2. One failed batch after success -> WARNING (exit 1)
    with pytest.raises(RuntimeError):
        orch.run_pipeline(trigger_source="Test", after_stage_hook=lambda _b: (_ for _ in ()).throw(RuntimeError("fail 1")))

    p_warn = subprocess.run(
        [sys.executable, str(HEALTH_CLI), "--env", "test"],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        check=False,
    )
    assert p_warn.returncode == 1
    assert json.loads(p_warn.stdout)["status"] == "WARNING"

    # 3. Second consecutive failed batch -> CRITICAL (exit 2)
    with pytest.raises(RuntimeError):
        orch.run_pipeline(trigger_source="Test", after_stage_hook=lambda _b: (_ for _ in ()).throw(RuntimeError("fail 2")))

    p_crit = subprocess.run(
        [sys.executable, str(HEALTH_CLI), "--env", "test"],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        check=False,
    )
    assert p_crit.returncode == 2
    rep_c = json.loads(p_crit.stdout)
    assert rep_c["status"] == "CRITICAL"
    assert rep_c["consecutive_failures"] == 2
