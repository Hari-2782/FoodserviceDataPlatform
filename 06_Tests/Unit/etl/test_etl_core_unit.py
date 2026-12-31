"""Offline unit tests for Phase 8B.2 core ETL plumbing, safety gates, retry, logging, and batch logic."""

from __future__ import annotations

import json
import logging
import sys
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock
from uuid import uuid4

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.batch import BatchLifecycleManager
from src.etl.config import (
    EtlPipelineConfig,
    EtlSettings,
    RetryPolicy,
    SqlRoleCredentials,
    load_etl_settings,
)
from src.etl.db import DatabaseConnectionManager, drain_cursor, verify_database_gate
from src.etl.exceptions import (
    ConcurrencyLockError,
    ConfigurationError,
    DataQualityError,
    FatalDbError,
    FinalisationError,
    SafetyAbortError,
    TransientDbError,
)
from src.etl.logging_config import JsonLineFormatter, configure_etl_logging
from src.etl.models import BatchMetrics, BatchRunRecord, WatermarkState, WatermarkUpdate
from src.etl.retry import extract_sql_error_code, is_transient_error, run_with_retry


class FakeCursor:
    def __init__(self, db_name: str = "DE_FOOD_CONTROL_TEST", extra_sets: int = 0) -> None:
        self._db_name = db_name
        self._remaining_sets = extra_sets
        self.executed: list[str] = []
        self.closed = False

    def execute(self, sql: str, *params):
        self.executed.append(sql)
        return self

    def fetchone(self):
        return (self._db_name,)

    def nextset(self) -> bool:
        if self._remaining_sets > 0:
            self._remaining_sets -= 1
            return True
        return False

    def close(self) -> None:
        self.closed = True


class FakeConnection:
    def __init__(self, db_name: str = "DE_FOOD_CONTROL_TEST", autocommit: bool = False) -> None:
        self.db_name = db_name
        self.autocommit = autocommit
        self.timeout = 0
        self.committed = False
        self.rolled_back = False
        self.closed = False
        self.cursors: list[FakeCursor] = []

    def cursor(self) -> FakeCursor:
        cur = FakeCursor(self.db_name)
        self.cursors.append(cur)
        return cur

    def commit(self) -> None:
        self.committed = True

    def rollback(self) -> None:
        self.rolled_back = True

    def close(self) -> None:
        self.closed = True


# ---------------------------------------------------------------------------
# 1. Configuration & Allow-list Safety Tests
# ---------------------------------------------------------------------------


def test_load_default_test_settings():
    settings = load_etl_settings(env="test")
    assert settings.env == "test"
    assert settings.auth_mode == "windows"
    assert settings.allow_production_writes is False
    assert settings.pipeline.pipeline_code == "ETL_FOODSERVICE_DW"
    assert settings.pipeline.business_timezone == "Asia/Colombo"
    assert settings.pipeline.sql_server_timezone == "Sri Lanka Standard Time"
    assert settings.databases.source_database == "DE_FOOD_SOURCE_DEV"
    assert settings.databases.dw_database == "DE_FOOD_DW_TEST"
    assert settings.databases.control_database == "DE_FOOD_CONTROL_TEST"
    conn_str = settings.build_odbc_connection_string("control")
    assert "Trusted_Connection=yes;" in conn_str
    assert "DATABASE=DE_FOOD_CONTROL_TEST;" in conn_str
    assert "PWD=" not in conn_str


def test_load_dev_settings_blocks_production_writes_by_default():
    settings = load_etl_settings(env="dev")
    assert settings.databases.dw_database == "DE_FOOD_DW"
    assert settings.databases.control_database == "DE_FOOD_CONTROL"
    assert settings.allow_production_writes is False

    mgr = DatabaseConnectionManager(settings, connector=MagicMock())
    with pytest.raises(SafetyAbortError, match="Production write"):
        with mgr.connect("dw", allow_write=True):
            pass
    with pytest.raises(SafetyAbortError, match="Production write"):
        with mgr.connect("control", allow_write=True):
            pass


@pytest.mark.parametrize(
    "blocked_db",
    ["DE_FOOD_SOURCE", "de_food_source", "master", "MASTER", "model", "msdb", "tempdb", "TempDB"],
)
def test_permanently_blocked_databases_rejected_in_config(blocked_db: str):
    base = load_etl_settings(env="test").pipeline.model_dump()
    base["environments"]["test"]["source_database"] = blocked_db
    with pytest.raises(SafetyAbortError, match="permanently blocked"):
        EtlSettings(env="test", pipeline=EtlPipelineConfig.model_validate(base))


def test_test_env_rejects_production_dw_target():
    base = load_etl_settings(env="test").pipeline.model_dump()
    base["environments"]["test"]["dw_database"] = "DE_FOOD_DW"
    with pytest.raises(SafetyAbortError, match="Test env DW database"):
        EtlSettings(env="test", pipeline=EtlPipelineConfig.model_validate(base))


def test_bench_test_source_allowed_only_in_test_env():
    base = load_etl_settings(env="test").pipeline.model_dump()
    base["environments"]["test"]["source_database"] = "DE_FOOD_SOURCE_BENCH_TEST"
    s_test = EtlSettings(env="test", pipeline=EtlPipelineConfig.model_validate(base))
    assert s_test.databases.source_database == "DE_FOOD_SOURCE_BENCH_TEST"

    base_dev = load_etl_settings(env="dev").pipeline.model_dump()
    base_dev["environments"]["dev"]["source_database"] = "DE_FOOD_SOURCE_BENCH_TEST"
    with pytest.raises(SafetyAbortError, match="not in allowed source databases"):
        EtlSettings(env="dev", pipeline=EtlPipelineConfig.model_validate(base_dev))


def test_source_snapshot_isolation_defaults_off_and_is_configurable():
    default_settings = load_etl_settings(env="test")
    assert default_settings.pipeline.use_source_snapshot_isolation is False

    raw = default_settings.pipeline.model_dump()
    raw["use_source_snapshot_isolation"] = True
    enabled_settings = EtlSettings(env="test", pipeline=EtlPipelineConfig.model_validate(raw))
    assert enabled_settings.pipeline.use_source_snapshot_isolation is True


def test_sql_auth_mode_requires_all_role_credentials():
    pipeline = load_etl_settings(env="test").pipeline
    with pytest.raises(ConfigurationError, match="SQL Authentication requires"):
        EtlSettings(env="test", auth_mode="sql", pipeline=pipeline)

    settings = EtlSettings(
        env="test",
        auth_mode="sql",
        pipeline=pipeline,
        sql_credentials={
            "source": SqlRoleCredentials(username="u_src", password="p1"),
            "dw": SqlRoleCredentials(username="u_dw", password="p2"),
            "control": SqlRoleCredentials(username="u_ctl", password="p3"),
        },
    )
    conn_str = settings.build_odbc_connection_string("dw")
    assert "UID=u_dw;" in conn_str
    assert "Trusted_Connection" not in conn_str


def test_retry_policy_validation():
    with pytest.raises(ValueError):
        RetryPolicy(max_attempts=3, backoff_seconds=[1.0])
    with pytest.raises(ValueError):
        RetryPolicy(max_attempts=2, backoff_seconds=[-1.0])


# ---------------------------------------------------------------------------
# 2. DB_NAME() Gate & Source Read-Only Enforcement Tests
# ---------------------------------------------------------------------------


def test_source_write_always_refused_before_connecting():
    settings = load_etl_settings(env="test")
    connector = MagicMock()
    mgr = DatabaseConnectionManager(settings, connector=connector)
    with pytest.raises(SafetyAbortError, match="strictly read-only"):
        with mgr.connect("source", allow_write=True):
            pass
    connector.assert_not_called()


def test_verify_database_gate_rejects_db_name_mismatch():
    settings = load_etl_settings(env="test")
    cur = FakeCursor(db_name="DE_FOOD_CONTROL")  # mismatch against DE_FOOD_CONTROL_TEST
    with pytest.raises(SafetyAbortError, match="Connected database"):
        verify_database_gate(cur, settings=settings, role="control", allow_write=True)


def test_connection_manager_sets_session_options_and_closes():
    settings = load_etl_settings(env="test")
    fake_conn = FakeConnection(db_name="DE_FOOD_CONTROL_TEST", autocommit=False)
    mgr = DatabaseConnectionManager(settings, connector=lambda *a, **kw: fake_conn)
    with mgr.connect("control", allow_write=True, autocommit=False) as conn:
        assert conn is fake_conn
        assert fake_conn.committed is True
        assert "SET XACT_ABORT ON" in fake_conn.cursors[0].executed[0]
        assert fake_conn.cursors[0].closed is True
    assert fake_conn.closed is True


def test_drain_cursor_consumes_all_result_sets():
    cur = FakeCursor(extra_sets=3)
    drain_cursor(cur)
    assert cur._remaining_sets == 0


# ---------------------------------------------------------------------------
# 3. Retry Classification & Backoff Tests
# ---------------------------------------------------------------------------


def test_transient_error_classification():
    assert extract_sql_error_code(Exception("40001", "[SQL Server]Deadlock victim (1205)")) == 1205
    assert extract_sql_error_code(Exception("HYT00", "[SQL Server]Timeout (-2)")) == -2

    # Regression: earlier parenthesized integer (e.g. VARCHAR(1205)) must NOT shadow native error (547)
    varchar_check_exc = Exception(
        "23000",
        "[Microsoft][ODBC Driver 18 for SQL Server][SQL Server]Column VARCHAR(1205) "
        "conflicted with CHECK constraint. (547) (SQLExecDirectW)",
    )
    assert extract_sql_error_code(varchar_check_exc) == 547
    assert is_transient_error(varchar_check_exc) is False

    assert is_transient_error(TransientDbError("temporary")) is True
    assert is_transient_error(Exception("40001", "Transaction was deadlocked (1205)")) is True
    assert is_transient_error(Exception("08S01", "Communication link failure")) is True
    assert is_transient_error(Exception("HYT00", "Query timeout expired (-2)")) is True

    # Never retry safety, config, DQ, lock, finalisation, constraint, or custom 50000-59999 errors
    assert is_transient_error(SafetyAbortError("blocked")) is False
    assert is_transient_error(ConfigurationError("bad cfg")) is False
    assert is_transient_error(DataQualityError("dq fail")) is False
    assert is_transient_error(ConcurrencyLockError("busy")) is False
    assert is_transient_error(FinalisationError("commit fail")) is False
    assert is_transient_error(FatalDbError("fatal")) is False
    assert is_transient_error(Exception("23000", "PK violation (2627)")) is False
    assert is_transient_error(Exception("42000", "Watermark regression (53007)")) is False


def test_run_with_retry_backoff_and_eventual_success():
    policy = RetryPolicy(max_attempts=3, backoff_seconds=[1.0, 3.0, 9.0])
    sleeps: list[float] = []
    attempts = {"count": 0}

    def flaky():
        attempts["count"] += 1
        if attempts["count"] < 3:
            raise Exception("08S01", "Communication link failure")
        return "ok"

    result = run_with_retry(flaky, policy, operation_name="TEST_OP", sleep_fn=sleeps.append)
    assert result == "ok"
    assert attempts["count"] == 3
    assert sleeps == [1.0, 3.0]


def test_run_with_retry_does_not_retry_fatal_error():
    policy = RetryPolicy(max_attempts=3, backoff_seconds=[1.0, 3.0, 9.0])
    sleeps: list[float] = []
    attempts = {"count": 0}

    def fatal():
        attempts["count"] += 1
        raise Exception("23000", "CHECK constraint violation (547)")

    with pytest.raises(Exception, match="547"):
        run_with_retry(fatal, policy, operation_name="FATAL_OP", sleep_fn=sleeps.append)
    assert attempts["count"] == 1
    assert sleeps == []


def test_run_with_retry_exhaustion_and_callback():
    policy = RetryPolicy(max_attempts=3, backoff_seconds=[1.0, 3.0, 9.0])
    sleeps: list[float] = []
    retry_events: list[int] = []

    def always_transient():
        raise Exception("08S01", "Communication link failure")

    with pytest.raises(Exception, match="Communication link failure"):
        run_with_retry(
            always_transient,
            policy,
            operation_name="EXHAUST_OP",
            on_retry=lambda attempt, exc: retry_events.append(attempt),
            sleep_fn=sleeps.append,
        )
    assert retry_events == [1, 2]
    assert sleeps == [1.0, 3.0]


# ---------------------------------------------------------------------------
# 4. Structured Logging Correlation & Redaction Tests
# ---------------------------------------------------------------------------


def test_structured_logging_redacts_secrets_and_correlates(tmp_path: Path):
    logger = configure_etl_logging(env="test", log_dir=tmp_path, level=logging.INFO, enable_file=True)
    bound = logger.with_batch(run_guid="11111111-2222-3333-4444-555555555555", batch_id=42)
    bound.info(
        "Connecting to database",
        step="INIT",
        password="super-secret-value",
        conn_str="DRIVER=...;PWD=super-secret-value;",
        safe_field="visible",
    )

    log_files = list(tmp_path.glob("etl_test_*.jsonl"))
    assert len(log_files) == 1
    line = json.loads(log_files[0].read_text(encoding="utf-8").strip())
    assert line["env"] == "test"
    assert line["batch_id"] == 42
    assert line["run_guid"] == "11111111-2222-3333-4444-555555555555"
    assert line["step"] == "INIT"
    assert line["password"] == "***REDACTED***"
    assert line["conn_str"] == "***REDACTED***"
    assert line["safe_field"] == "visible"
    assert "super-secret-value" not in log_files[0].read_text(encoding="utf-8")


def test_structured_logging_scrubs_pwd_in_message_exception_and_nested_fields(tmp_path: Path):
    logger = configure_etl_logging(env="test", log_dir=tmp_path, level=logging.INFO, enable_file=True)
    logger.error(
        "ODBC failed with DRIVER={ODBC};UID=etl_user;PWD=TopSecret99!;DATABASE=DE_FOOD_DW_TEST;",
        step="CONNECT",
        nested={"details": "Login failed for PASSWORD=AnotherSecret42;", "items": ["PWD=ListSecret7;"]},
    )
    raw_text = list(tmp_path.glob("etl_test_*.jsonl"))[0].read_text(encoding="utf-8")
    assert "TopSecret99!" not in raw_text
    assert "AnotherSecret42" not in raw_text
    assert "ListSecret7" not in raw_text
    record = json.loads(raw_text.strip())
    assert "PWD=***REDACTED***" in record["message"]
    assert "PASSWORD=***REDACTED***" in record["nested"]["details"]
    assert "PWD=***REDACTED***" in record["nested"]["items"][0]


# ---------------------------------------------------------------------------
# 5. BatchLifecycleManager Unit Tests (Mocked Control DB)
# ---------------------------------------------------------------------------


def test_ambiguous_partial_state_raises_54099():
    settings = load_etl_settings(env="test")
    fake_conn = FakeConnection(db_name="DE_FOOD_CONTROL_TEST", autocommit=True)
    db_mgr = DatabaseConnectionManager(settings, connector=lambda *a, **kw: fake_conn)
    repo = MagicMock()
    logger = configure_etl_logging(env="test", enable_file=False)
    mgr = BatchLifecycleManager(settings, db_mgr, repo, logger)

    now = datetime.now(timezone.utc)
    batch = BatchRunRecord(
        batch_id=99,
        pipeline_id=1,
        run_guid=uuid4(),
        source_database="DE_FOOD_SOURCE_DEV",
        target_database="DE_FOOD_DW_TEST",
        status="Running",
        trigger_source="Test",
        started_at_utc=now,
    )
    # Simulate an impossible partial state: BatchRun=Succeeded, but only 1 of 2 watermarks advanced
    repo.get_batch_run.return_value = batch.model_copy(update={"status": "Succeeded"})
    repo.list_active_watermarks.return_value = [
        WatermarkState(
            watermark_id=1,
            pipeline_id=1,
            source_database="DE_FOOD_SOURCE_DEV",
            source_schema="core",
            source_table="Product",
            extraction_strategy="FULL_HASH",
            last_reconciled_batch_id=99,
        ),
        WatermarkState(
            watermark_id=2,
            pipeline_id=1,
            source_database="DE_FOOD_SOURCE_DEV",
            source_schema="core",
            source_table="Customer",
            extraction_strategy="FULL_HASH",
            last_reconciled_batch_id=None,
        ),
    ]

    with pytest.raises(FinalisationError) as exc_info:
        mgr._reconcile_ambiguous_commit(
            batch=batch,
            metrics=BatchMetrics(),
            target_wm_ids={1, 2},
            commit_error=RuntimeError("08S01 simulated"),
        )
    assert exc_info.value.error_code == 54099


def test_open_batch_rejects_non_autocommit_lock_connection():
    settings = load_etl_settings(env="test")
    db_mgr = DatabaseConnectionManager(settings, connector=MagicMock())
    repo = MagicMock()
    logger = configure_etl_logging(env="test", enable_file=False)
    mgr = BatchLifecycleManager(settings, db_mgr, repo, logger)

    bad_lock_conn = FakeConnection(db_name="DE_FOOD_CONTROL_TEST", autocommit=False)
    with pytest.raises(ConfigurationError, match="autocommit=True"):
        mgr.open_batch(bad_lock_conn, trigger_source="Test")
    repo.acquire_applock.assert_not_called()


def test_open_batch_rejects_disabled_pipeline_and_releases_applock():
    from src.etl.models import PipelineRecord

    settings = load_etl_settings(env="test")
    db_mgr = DatabaseConnectionManager(settings, connector=MagicMock())
    repo = MagicMock()
    repo.get_pipeline.return_value = PipelineRecord(
        pipeline_id=1,
        pipeline_code="ETL_FOODSERVICE_DW",
        pipeline_name="Test",
        target_layer="DW",
        source_database="DE_FOOD_SOURCE_DEV",
        target_database="DE_FOOD_DW_TEST",
        is_enabled=False,
    )
    logger = configure_etl_logging(env="test", enable_file=False)
    mgr = BatchLifecycleManager(settings, db_mgr, repo, logger)

    lock_conn = FakeConnection(db_name="DE_FOOD_CONTROL_TEST", autocommit=True)
    with pytest.raises(ConcurrencyLockError, match="disabled"):
        mgr.open_batch(lock_conn, trigger_source="Test")
    repo.acquire_applock.assert_called_once()
    repo.release_applock.assert_called_once_with(lock_conn, resource_name=mgr.applock_resource)


def test_finalise_batch_rejects_empty_and_duplicate_watermark_updates():
    settings = load_etl_settings(env="test")
    connector = MagicMock()
    db_mgr = DatabaseConnectionManager(settings, connector=connector)
    repo = MagicMock()
    logger = configure_etl_logging(env="test", enable_file=False)
    mgr = BatchLifecycleManager(settings, db_mgr, repo, logger)

    batch = BatchRunRecord(
        batch_id=10,
        pipeline_id=1,
        run_guid=uuid4(),
        source_database="DE_FOOD_SOURCE_DEV",
        target_database="DE_FOOD_DW_TEST",
        status="Running",
        trigger_source="Test",
        started_at_utc=datetime.now(timezone.utc),
    )

    with pytest.raises(ConfigurationError, match="at least one"):
        mgr.finalise_batch_atomically(batch=batch, metrics=BatchMetrics(), watermark_updates=[])

    dup = [WatermarkUpdate(watermark_id=1), WatermarkUpdate(watermark_id=1)]
    with pytest.raises(ConfigurationError, match="Duplicate watermark_id"):
        mgr.finalise_batch_atomically(batch=batch, metrics=BatchMetrics(), watermark_updates=dup)
    connector.assert_not_called()


def test_finalise_batch_closes_txn_conn_before_calling_fail_batch():
    events: list[str] = []

    class TrackingConn(FakeConnection):
        def rollback(self) -> None:
            events.append("rollback")
            raise RuntimeError("socket already broken")

        def close(self) -> None:
            events.append("close")
            super().close()

    settings = load_etl_settings(env="test")
    txn_conn = TrackingConn(db_name="DE_FOOD_CONTROL_TEST", autocommit=False)
    db_mgr = DatabaseConnectionManager(settings, connector=lambda *a, **kw: txn_conn)
    repo = MagicMock()
    repo.mark_batch_succeeded_in_txn.side_effect = RuntimeError("SQL error inside txn")
    logger = configure_etl_logging(env="test", enable_file=False)
    mgr = BatchLifecycleManager(settings, db_mgr, repo, logger)
    mgr.fail_batch = lambda **kwargs: events.append("fail_batch")  # type: ignore[method-assign]

    batch = BatchRunRecord(
        batch_id=11,
        pipeline_id=1,
        run_guid=uuid4(),
        source_database="DE_FOOD_SOURCE_DEV",
        target_database="DE_FOOD_DW_TEST",
        status="Running",
        trigger_source="Test",
        started_at_utc=datetime.now(timezone.utc),
    )

    with pytest.raises(FinalisationError):
        mgr.finalise_batch_atomically(
            batch=batch,
            metrics=BatchMetrics(),
            watermark_updates=[WatermarkUpdate(watermark_id=1)],
        )
    assert events == ["rollback", "close", "fail_batch"]


def test_reconcile_ambiguous_commit_retries_transient_probe_and_succeeds():
    settings = load_etl_settings(env="test")
    settings.pipeline.retry.backoff_seconds = [0.0, 0.0, 0.0]
    probe_attempts = {"count": 0}

    def flaky_connector(*args, **kwargs):
        probe_attempts["count"] += 1
        if probe_attempts["count"] == 1:
            raise Exception("08S01", "Communication link failure during reconnect")
        return FakeConnection(db_name="DE_FOOD_CONTROL_TEST", autocommit=True)

    db_mgr = DatabaseConnectionManager(settings, connector=flaky_connector)
    repo = MagicMock()
    now = datetime.now(timezone.utc)
    batch = BatchRunRecord(
        batch_id=77,
        pipeline_id=1,
        run_guid=uuid4(),
        source_database="DE_FOOD_SOURCE_DEV",
        target_database="DE_FOOD_DW_TEST",
        status="Running",
        trigger_source="Test",
        started_at_utc=now,
    )
    repo.get_batch_run.return_value = batch.model_copy(update={"status": "Succeeded"})
    repo.list_active_watermarks.return_value = [
        WatermarkState(
            watermark_id=1,
            pipeline_id=1,
            source_database="DE_FOOD_SOURCE_DEV",
            source_schema="core",
            source_table="Product",
            extraction_strategy="FULL_HASH",
            last_reconciled_batch_id=77,
        )
    ]
    logger = configure_etl_logging(env="test", enable_file=False)
    mgr = BatchLifecycleManager(settings, db_mgr, repo, logger)

    outcome = mgr._reconcile_ambiguous_commit(
        batch=batch,
        metrics=BatchMetrics(),
        target_wm_ids={1},
        commit_error=RuntimeError("08S01 commit ACK lost"),
    )
    assert probe_attempts["count"] == 2
    assert outcome.status == "Succeeded"
    assert outcome.commit_verified_after_disconnect is True
    repo.advance_watermark_in_txn.assert_not_called()
