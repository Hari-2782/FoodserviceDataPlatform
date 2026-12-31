"""Live integration tests for Phase 8B.2 atomic Control DB finalisation and connection safety.

Targets DE_FOOD_CONTROL_TEST on localhost\\DEPROJECT_RE ONLY using Windows Authentication.
Never writes to DE_FOOD_SOURCE, DE_FOOD_SOURCE_DEV, DE_FOOD_DW, or DE_FOOD_CONTROL.
"""

from __future__ import annotations

import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pyodbc
import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.batch import BatchLifecycleManager
from src.etl.config import load_etl_settings
from src.etl.control.repository import ControlRepository
from src.etl.db import DatabaseConnectionManager, drain_cursor
from src.etl.exceptions import ConcurrencyLockError, FinalisationError, SafetyAbortError
from src.etl.logging_config import configure_etl_logging
from src.etl.models import (
    BatchMetrics,
    DataQualityRecord,
    QuarantineRecord,
    WatermarkState,
    WatermarkUpdate,
)


def _reset_control_test_db(db_mgr: DatabaseConnectionManager) -> None:
    """Restore DE_FOOD_CONTROL_TEST to its pristine Phase 8A seeded state (0 batches, 14 NULL watermarks)."""
    with db_mgr.connect("control", allow_write=True, autocommit=False) as conn:
        cur = conn.cursor()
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
        conn.commit()


def _build_valid_updates(
    watermarks: list[WatermarkState],
    *,
    ts_utc: datetime,
    secondary_base: int = 1000,
) -> list[WatermarkUpdate]:
    """Build valid WatermarkUpdate objects for all 14 seeded watermarks."""
    updates: list[WatermarkUpdate] = []
    for idx, wm in enumerate(watermarks, start=1):
        if wm.extraction_strategy == "FULL_HASH":
            updates.append(
                WatermarkUpdate(
                    watermark_id=wm.watermark_id,
                    new_watermark_utc=ts_utc,
                    new_secondary_key=None,
                )
            )
        elif wm.extraction_strategy == "COMPOSITE_TS_PK":
            updates.append(
                WatermarkUpdate(
                    watermark_id=wm.watermark_id,
                    new_watermark_utc=ts_utc,
                    new_secondary_key=secondary_base + idx,
                )
            )
        elif wm.extraction_strategy == "MONOTONIC_PK":
            updates.append(
                WatermarkUpdate(
                    watermark_id=wm.watermark_id,
                    new_watermark_utc=None,
                    new_secondary_key=secondary_base + idx,
                )
            )
        else:
            raise AssertionError(f"Unexpected strategy: {wm.extraction_strategy}")
    return updates


@pytest.fixture()
def control_env():
    settings = load_etl_settings(env="test", auth_mode="windows")
    assert settings.databases.control_database == "DE_FOOD_CONTROL_TEST"
    db_mgr = DatabaseConnectionManager(settings)
    repo = ControlRepository()
    logger = configure_etl_logging(env="test", enable_file=False)
    lifecycle = BatchLifecycleManager(settings, db_mgr, repo, logger)

    _reset_control_test_db(db_mgr)
    try:
        yield settings, db_mgr, repo, lifecycle
    finally:
        _reset_control_test_db(db_mgr)


# ---------------------------------------------------------------------------
# 1. Connection & Read-Only / Production Write Safety Gates (Live DB)
# ---------------------------------------------------------------------------


def test_live_connection_safety_gates():
    test_settings = load_etl_settings(env="test", auth_mode="windows")
    test_mgr = DatabaseConnectionManager(test_settings)

    # Source DEV read-only succeeds; write refused
    with test_mgr.connect("source", allow_write=False, autocommit=True) as conn:
        cur = conn.cursor()
        cur.execute("SELECT DB_NAME();")
        assert cur.fetchone()[0] == "DE_FOOD_SOURCE_DEV"
    with pytest.raises(SafetyAbortError):
        with test_mgr.connect("source", allow_write=True):
            pass

    # DW TEST and Control TEST verified
    with test_mgr.connect("dw", allow_write=False, autocommit=True) as conn:
        cur = conn.cursor()
        cur.execute("SELECT DB_NAME();")
        assert cur.fetchone()[0] == "DE_FOOD_DW_TEST"
    with test_mgr.connect("control", allow_write=False, autocommit=True) as conn:
        cur = conn.cursor()
        cur.execute("SELECT DB_NAME();")
        assert cur.fetchone()[0] == "DE_FOOD_CONTROL_TEST"

    # Dev/Prod DW and Control writes blocked by default
    dev_settings = load_etl_settings(env="dev", auth_mode="windows")
    dev_mgr = DatabaseConnectionManager(dev_settings)
    with pytest.raises(SafetyAbortError):
        with dev_mgr.connect("dw", allow_write=True):
            pass
    with pytest.raises(SafetyAbortError):
        with dev_mgr.connect("control", allow_write=True):
            pass


# ---------------------------------------------------------------------------
# 2. Successful Atomic Finalisation (BatchRun=Succeeded + all 14 watermarks)
# ---------------------------------------------------------------------------


def test_atomic_finalisation_success_advances_all_14_watermarks(control_env):
    _, db_mgr, repo, lifecycle = control_env
    metrics = BatchMetrics(rows_extracted=16652, rows_staged=16652, rows_inserted=1000, rows_updated=50)
    ts = datetime(2026, 12, 31, 12, 0, 0)

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        pipeline, batch, watermarks = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            assert len(watermarks) == 14
            updates = _build_valid_updates(watermarks, ts_utc=ts)
            outcome = lifecycle.finalise_batch_atomically(
                batch=batch,
                metrics=metrics,
                watermark_updates=updates,
            )
            assert outcome.status == "Succeeded"
            assert outcome.watermarks_advanced == 14
            assert outcome.commit_verified_after_disconnect is False
        finally:
            lifecycle.release_lock(lock_conn)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as verify_conn:
        persisted = repo.get_batch_run(verify_conn, batch.batch_id)
        assert persisted is not None
        assert persisted.status == "Succeeded"
        assert persisted.ended_at_utc is not None
        assert persisted.staging_retained_until_utc is not None
        assert persisted.rows_extracted == 16652

        after_wms = repo.list_active_watermarks(verify_conn, pipeline.pipeline_id)
        assert len(after_wms) == 14
        assert all(w.last_reconciled_batch_id == batch.batch_id for w in after_wms)


# ---------------------------------------------------------------------------
# 3. SQL-Side Failure on Watermark #14 (NULL key 53006 & Regression 53007)
# ---------------------------------------------------------------------------


def test_atomic_finalisation_sql_failure_on_wm14_null_key_rolls_back_all(control_env):
    """Watermark #1-#13 succeed inside the transaction; #14 fails with SQL error 53006.

    Verifies 0 of 14 watermarks advance and BatchRun is persisted as Failed.
    """
    _, db_mgr, repo, lifecycle = control_env
    ts = datetime(2026, 12, 31, 12, 0, 0)

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        pipeline, batch, watermarks = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            updates = _build_valid_updates(watermarks, ts_utc=ts)
            # Watermark #14 (highest WatermarkID) is MONOTONIC_PK or COMPOSITE_TS_PK — NULL secondary key triggers 53006
            updates[-1] = WatermarkUpdate(
                watermark_id=updates[-1].watermark_id,
                new_watermark_utc=None,
                new_secondary_key=None,
            )
            with pytest.raises(FinalisationError) as exc_info:
                lifecycle.finalise_batch_atomically(
                    batch=batch,
                    metrics=BatchMetrics(rows_extracted=500, rows_staged=500),
                    watermark_updates=updates,
                )
            assert exc_info.value.error_code in (53005, 53006)
        finally:
            lifecycle.release_lock(lock_conn)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as verify_conn:
        persisted = repo.get_batch_run(verify_conn, batch.batch_id)
        assert persisted is not None
        assert persisted.status == "Failed"
        assert persisted.staging_retained_until_utc is None
        assert persisted.error_code in (53005, 53006)

        after_wms = repo.list_active_watermarks(verify_conn, pipeline.pipeline_id)
        assert all(w.last_reconciled_batch_id is None for w in after_wms)
        assert all(w.last_watermark_utc is None for w in after_wms)
        assert all(w.last_secondary_key is None for w in after_wms)


def test_atomic_finalisation_sql_regression_53007_on_wm14_preserves_prior_batch(control_env):
    """After Batch 1 commits all 14 watermarks, Batch 2 regresses Watermark #14 (error 53007).

    Verifies all 14 watermarks remain at Batch 1 (0 advanced to Batch 2) and Batch 2 is Failed.
    """
    _, db_mgr, repo, lifecycle = control_env
    t1 = datetime(2026, 12, 31, 12, 0, 0)
    t2 = t1 + timedelta(minutes=10)

    # Batch 1: valid baseline commit
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        pipeline, batch1, wms1 = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            lifecycle.finalise_batch_atomically(
                batch=batch1,
                metrics=BatchMetrics(rows_extracted=100),
                watermark_updates=_build_valid_updates(wms1, ts_utc=t1, secondary_base=2000),
            )
        finally:
            lifecycle.release_lock(lock_conn)

    # Batch 2: valid updates for #1..#13, regression on #14
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch2, wms2 = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            updates2 = _build_valid_updates(wms2, ts_utc=t2, secondary_base=3000)
            last_wm = wms2[-1]
            # Regress #14 below Batch 1's value
            updates2[-1] = WatermarkUpdate(
                watermark_id=last_wm.watermark_id,
                new_watermark_utc=(t1 - timedelta(minutes=5)) if last_wm.last_watermark_utc else None,
                new_secondary_key=(last_wm.last_secondary_key - 1) if last_wm.last_secondary_key else None,
            )
            with pytest.raises(FinalisationError) as exc_info:
                lifecycle.finalise_batch_atomically(
                    batch=batch2,
                    metrics=BatchMetrics(rows_extracted=200),
                    watermark_updates=updates2,
                )
            assert exc_info.value.error_code == 53007
        finally:
            lifecycle.release_lock(lock_conn)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as verify_conn:
        b2 = repo.get_batch_run(verify_conn, batch2.batch_id)
        assert b2 is not None and b2.status == "Failed" and b2.error_code == 53007
        after_wms = repo.list_active_watermarks(verify_conn, pipeline.pipeline_id)
        # Every single watermark must still belong to Batch 1 — zero partial advancement!
        assert all(w.last_reconciled_batch_id == batch1.batch_id for w in after_wms)


# ---------------------------------------------------------------------------
# 4. Python-Side Exception During Finalisation (After All 14 WMs in Txn)
# ---------------------------------------------------------------------------


def test_atomic_finalisation_python_exception_rolls_back_all_14_watermarks(control_env):
    _, db_mgr, repo, lifecycle = control_env
    ts = datetime(2026, 12, 31, 12, 0, 0)

    def boom_before_commit() -> None:
        raise RuntimeError("Simulated Python crash after all 14 usp_AdvanceWatermark calls")

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        pipeline, batch, watermarks = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            updates = _build_valid_updates(watermarks, ts_utc=ts)
            with pytest.raises(FinalisationError, match="Simulated Python crash"):
                lifecycle.finalise_batch_atomically(
                    batch=batch,
                    metrics=BatchMetrics(rows_extracted=100),
                    watermark_updates=updates,
                    pre_commit_hook=boom_before_commit,
                )
        finally:
            lifecycle.release_lock(lock_conn)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as verify_conn:
        persisted = repo.get_batch_run(verify_conn, batch.batch_id)
        assert persisted is not None
        assert persisted.status == "Failed"
        assert persisted.staging_retained_until_utc is None
        after_wms = repo.list_active_watermarks(verify_conn, pipeline.pipeline_id)
        assert all(w.last_reconciled_batch_id is None for w in after_wms)


def test_atomic_finalisation_python_exception_mid_loop_at_wm7_rolls_back_all(control_env, monkeypatch):
    """Raise a Python RuntimeError on watermark call #7 of 14 (after #1-#6 succeed in-txn).

    Confirms calls #8-#14 are never attempted, outer txn rolls back cleanly,
    BatchRun.Status = 'Failed', and 0 of 14 watermarks persist.
    """
    _, db_mgr, repo, lifecycle = control_env
    ts = datetime(2026, 12, 31, 12, 0, 0)
    original_advance = repo.advance_watermark_in_txn
    call_count = {"n": 0}

    def fail_on_seventh_call(cur, *, batch_id, update):
        call_count["n"] += 1
        if call_count["n"] == 7:
            raise RuntimeError("Simulated mid-loop Python exception on watermark call #7 of 14")
        return original_advance(cur, batch_id=batch_id, update=update)

    monkeypatch.setattr(repo, "advance_watermark_in_txn", fail_on_seventh_call)

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        pipeline, batch, watermarks = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            assert len(watermarks) == 14
            updates = _build_valid_updates(watermarks, ts_utc=ts)
            with pytest.raises(FinalisationError, match="watermark call #7 of 14"):
                lifecycle.finalise_batch_atomically(
                    batch=batch,
                    metrics=BatchMetrics(rows_extracted=700, rows_staged=700),
                    watermark_updates=updates,
                )
        finally:
            lifecycle.release_lock(lock_conn)

    # Confirm exactly 7 calls were attempted and calls #8-#14 were never invoked
    assert call_count["n"] == 7

    with db_mgr.connect("control", allow_write=False, autocommit=True) as verify_conn:
        persisted = repo.get_batch_run(verify_conn, batch.batch_id)
        assert persisted is not None
        assert persisted.status == "Failed"
        assert persisted.staging_retained_until_utc is None
        assert persisted.error_message is not None
        assert "watermark call #7 of 14" in persisted.error_message

        after_wms = repo.list_active_watermarks(verify_conn, pipeline.pipeline_id)
        assert len(after_wms) == 14
        assert all(w.last_reconciled_batch_id is None for w in after_wms)
        assert all(w.last_watermark_utc is None for w in after_wms)
        assert all(w.last_secondary_key is None for w in after_wms)


# ---------------------------------------------------------------------------
# 5. Commit / ACK Failure — Both Outcomes (Rolled Back vs. Actually Committed)
# ---------------------------------------------------------------------------


def test_atomic_finalisation_commit_ack_loss_when_rolled_back(control_env):
    """Simulate network drop BEFORE SQL Server commits: reconnect confirms Running + 0 WMs -> mark Failed."""
    _, db_mgr, repo, lifecycle = control_env
    ts = datetime(2026, 12, 31, 12, 0, 0)

    def fail_before_commit(conn: pyodbc.Connection) -> None:
        # Do NOT commit; raise transient 08S01 disconnect error
        raise pyodbc.OperationalError("08S01", "[ODBC Driver 18] Communication link failure during commit")

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        pipeline, batch, watermarks = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            updates = _build_valid_updates(watermarks, ts_utc=ts)
            with pytest.raises(FinalisationError) as exc_info:
                lifecycle.finalise_batch_atomically(
                    batch=batch,
                    metrics=BatchMetrics(rows_extracted=100),
                    watermark_updates=updates,
                    commit_fn=fail_before_commit,
                )
            assert exc_info.value.error_code == 54002
        finally:
            lifecycle.release_lock(lock_conn)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as verify_conn:
        persisted = repo.get_batch_run(verify_conn, batch.batch_id)
        assert persisted is not None
        assert persisted.status == "Failed"
        assert persisted.error_code == 54002
        after_wms = repo.list_active_watermarks(verify_conn, pipeline.pipeline_id)
        assert all(w.last_reconciled_batch_id is None for w in after_wms)


def test_atomic_finalisation_commit_ack_loss_when_actually_committed(control_env):
    """Simulate network drop AFTER SQL Server commits: reconnect confirms Succeeded + 14/14 WMs -> report Succeeded."""
    _, db_mgr, repo, lifecycle = control_env
    ts = datetime(2026, 12, 31, 12, 0, 0)

    def commit_then_lose_ack(conn: pyodbc.Connection) -> None:
        conn.commit()
        raise pyodbc.OperationalError("08S01", "[ODBC Driver 18] Connection lost while reading commit ACK")

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        pipeline, batch, watermarks = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            updates = _build_valid_updates(watermarks, ts_utc=ts)
            outcome = lifecycle.finalise_batch_atomically(
                batch=batch,
                metrics=BatchMetrics(rows_extracted=100),
                watermark_updates=updates,
                commit_fn=commit_then_lose_ack,
            )
            assert outcome.status == "Succeeded"
            assert outcome.watermarks_advanced == 14
            assert outcome.commit_verified_after_disconnect is True
        finally:
            lifecycle.release_lock(lock_conn)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as verify_conn:
        persisted = repo.get_batch_run(verify_conn, batch.batch_id)
        assert persisted is not None and persisted.status == "Succeeded"
        after_wms = repo.list_active_watermarks(verify_conn, pipeline.pipeline_id)
        assert all(w.last_reconciled_batch_id == batch.batch_id for w in after_wms)


# ---------------------------------------------------------------------------
# 6. Single-Flight Applock & Stale Running Batch Detection
# ---------------------------------------------------------------------------


def test_single_flight_applock_and_stale_batch_handling(control_env):
    _, db_mgr, repo, lifecycle = control_env

    # Session 1 holds the applock and opens a Running batch
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock1:
        _, batch1, _ = lifecycle.open_batch(lock1, trigger_source="Test")
        try:
            # Session 2 must be rejected immediately by sp_getapplock (timeout=0)
            with db_mgr.connect("control", allow_write=True, autocommit=True) as lock2:
                with pytest.raises(ConcurrencyLockError, match="applock"):
                    lifecycle.open_batch(lock2, trigger_source="Test")
        finally:
            lifecycle.release_lock(lock1)

    # Batch 1 is still Running (simulating a crashed prior worker after lock release)
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock3:
        with pytest.raises(ConcurrencyLockError, match="Stale Running batch"):
            lifecycle.open_batch(lock3, trigger_source="Test", abandon_stale=False)

        # With abandon_stale=True, Batch 1 is marked Failed (54001) and Batch 2 opens cleanly
        _, batch2, _ = lifecycle.open_batch(lock3, trigger_source="Retry", retry_of_batch_id=batch1.batch_id, abandon_stale=True)
        try:
            assert batch2.retry_of_batch_id == batch1.batch_id
            b1_after = repo.get_batch_run(lock3, batch1.batch_id)
            assert b1_after is not None and b1_after.status == "Failed" and b1_after.error_code == 54001
        finally:
            lifecycle.release_lock(lock3)


# ---------------------------------------------------------------------------
# 7. Auxiliary ControlRepository Writes (DQ Result, Quarantine, Cancel)
# ---------------------------------------------------------------------------


def test_control_repository_dq_quarantine_and_cancel_lifecycle(control_env):
    _, db_mgr, repo, lifecycle = control_env

    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch, _ = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            dq_id = repo.record_dq_result(
                lock_conn,
                DataQualityRecord(
                    batch_id=batch.batch_id,
                    rule_code="DQ_CORE_DISAPPEAR",
                    rule_name="Core key disappearance threshold",
                    target_object="dw.DimProduct",
                    severity="Warning",
                    passed=True,
                    expected_value="532",
                    actual_value="532",
                    details="0 missing core keys",
                ),
            )
            assert dq_id > 0

            q_json_id = repo.record_quarantine(
                lock_conn,
                QuarantineRecord(
                    batch_id=batch.batch_id,
                    source_table="core.Product",
                    business_key="PRD-TEST-999",
                    issue_type="CoreDisappearance",
                    severity="Warning",
                    reason="Missing from full extract snapshot",
                    payload_format="Json",
                    payload_json='{"ProductCode":"PRD-TEST-999"}',
                ),
            )
            assert q_json_id > 0

            q_raw_id = repo.record_quarantine(
                lock_conn,
                QuarantineRecord(
                    batch_id=batch.batch_id,
                    source_table="sales.SalesOrder",
                    business_key="SO-BAD-RAW",
                    issue_type="DqViolation",
                    severity="Error",
                    reason="Malformed upstream payload",
                    payload_format="RawText",
                    raw_payload="RAW|MALFORMED|ROW",
                ),
            )
            assert q_raw_id > 0

            repo.mark_batch_cancelled(lock_conn, batch_id=batch.batch_id, reason="Operator cancelled test run")
        finally:
            lifecycle.release_lock(lock_conn)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as verify_conn:
        persisted = repo.get_batch_run(verify_conn, batch.batch_id)
        assert persisted is not None
        assert persisted.status == "Cancelled"
        assert persisted.ended_at_utc is not None
        assert persisted.staging_retained_until_utc is None
        assert persisted.error_message == "Operator cancelled test run"
