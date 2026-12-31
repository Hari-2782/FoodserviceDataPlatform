"""Live TEST-DB integration tests for Phase 12 alerting integration.

Targets DE_FOOD_SOURCE_DEV (read-only) -> DE_FOOD_DW_TEST + DE_FOOD_CONTROL_TEST ONLY.
NEVER sends real external notifications (enabled=False / mocked local adapters only).
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.config import load_etl_settings
from src.etl.db import DatabaseConnectionManager, drain_cursor
from src.etl.exceptions import ConcurrencyLockError, DataQualityError
from src.etl.extract.specs import ALL_STAGING_TARGETS
from src.etl.logging_config import configure_etl_logging
from src.etl.monitoring.alerts import (
    AlertAdapter,
    AlertConfig,
    AlertDispatcher,
    AlertEvent,
    LoggingAlertAdapter,
    WebhookAlertAdapter,
)
from src.etl.runner import EtlOrchestrator

HEALTH_CLI = ETL_PYTHON_ROOT / "scripts" / "etl_health_report.py"


class _ExplodingAdapter(AlertAdapter):
    name = "local_log"

    def send(self, event: AlertEvent, *, timeout_seconds: float) -> None:  # noqa: ARG002
        raise RuntimeError("Alert backend exploded")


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
def alert_env(tmp_path: Path):
    settings = load_etl_settings(env="test", auth_mode="windows")
    db_mgr = DatabaseConnectionManager(settings)
    logger = configure_etl_logging(env="test", enable_file=False)
    _reset_test_dbs(db_mgr)
    try:
        yield settings, db_mgr, logger, tmp_path
    finally:
        _reset_test_dbs(db_mgr)


def test_orchestrator_emits_alert_on_dq_and_full_reload_and_never_sends_external(alert_env):
    settings, db_mgr, logger, tmp_path = alert_env
    local = LoggingAlertAdapter()
    webhook = WebhookAlertAdapter(url="https://example.invalid/never-called")
    cfg = AlertConfig(
        enabled=False,
        dedup_window_seconds=3600,
        audit_log_path=tmp_path / "audit.jsonl",
        dedup_state_path=tmp_path / "dedup.json",
    )
    dispatcher = AlertDispatcher(cfg, adapters=[local, webhook])
    orch = EtlOrchestrator(settings, db_mgr, logger, alert_dispatcher=dispatcher)

    # Inject a reconciliation/DQ failure after staging (delete 1 staged SalesOrderLine row)
    def _delete_one_staged_row(batch_id: int) -> None:
        with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
            cur = dw_conn.cursor()
            cur.execute(
                "DELETE TOP (1) FROM [stg].[SalesOrderLine] WHERE [BatchID] = ?;",
                batch_id,
            )
            dw_conn.commit()
            cur.close()

    with patch("src.etl.monitoring.alerts.urllib.request.urlopen") as mock_http:
        # 1. Incremental DQ/reconciliation failure emits local alert and skips disabled webhook
        with pytest.raises(DataQualityError):
            orch.run_pipeline(
                trigger_source="Test",
                full_reload=False,
                after_stage_hook=_delete_one_staged_row,
            )
        # 2. Full-reload failure gets a DISTINCT dedup key and emits its own alert
        with pytest.raises(DataQualityError):
            orch.run_pipeline(
                trigger_source="Test",
                full_reload=True,
                after_stage_hook=_delete_one_staged_row,
            )
        assert mock_http.call_count == 0

    assert len(local.events) == 2
    assert local.events[0].details["category"] == "DQ_OR_RECONCILIATION"
    assert local.events[0].details["full_reload"] is False
    assert local.events[1].details["category"] == "DQ_OR_RECONCILIATION"
    assert local.events[1].details["full_reload"] is True
    assert "(FULL RELOAD)" in local.events[1].title
    assert local.events[1].details["consecutive_failures"] == 2
    assert local.events[1].details["dq_failures"] >= 1

    audit_rows = [
        json.loads(line)
        for line in (tmp_path / "audit.jsonl").read_text(encoding="utf-8").strip().splitlines()
    ]
    assert [r["status"] for r in audit_rows] == [
        "DELIVERED",
        "SKIPPED_DISABLED",
        "DELIVERED",
        "SKIPPED_DISABLED",
    ]


def test_exploding_alert_adapter_never_hides_etl_exception(alert_env):
    settings, db_mgr, logger, _ = alert_env
    cfg = AlertConfig(enabled=True, max_retries=0, retry_backoff_seconds=0.0)
    dispatcher = AlertDispatcher(cfg, adapters=[_ExplodingAdapter()])
    orch = EtlOrchestrator(settings, db_mgr, logger, alert_dispatcher=dispatcher)

    # Create a real stale Running batch to trigger ConcurrencyLockError from open_batch()
    with db_mgr.connect("control", allow_write=True, autocommit=False) as ctl_conn:
        cur = ctl_conn.cursor()
        cur.execute(
            """
            DECLARE @pid INT = (SELECT PipelineID FROM [ctl].[Pipeline] WHERE PipelineCode = 'ETL_FOODSERVICE_DW');
            INSERT INTO [ctl].[BatchRun] (PipelineID, SourceDatabase, TargetDatabase, Status, TriggerSource, StartedAtUtc)
            VALUES (@pid, 'DE_FOOD_SOURCE_DEV', 'DE_FOOD_DW_TEST', 'Running', 'Test', DATEADD(HOUR, -3, SYSUTCDATETIME()));
            """
        )
        ctl_conn.commit()
        cur.close()

    with pytest.raises(ConcurrencyLockError):
        orch.run_pipeline(trigger_source="Test")


def test_health_cli_dispatch_alerts_writes_audit_and_suppresses_duplicates(alert_env):
    _, db_mgr, _, tmp_path = alert_env
    audit_path = tmp_path / "health_audit.jsonl"
    dedup_path = tmp_path / "health_dedup.json"

    # Insert a stale Running batch so health CLI reports CRITICAL (exit=2)
    with db_mgr.connect("control", allow_write=True, autocommit=False) as ctl_conn:
        cur = ctl_conn.cursor()
        cur.execute(
            """
            DECLARE @pid INT = (SELECT PipelineID FROM [ctl].[Pipeline] WHERE PipelineCode = 'ETL_FOODSERVICE_DW');
            INSERT INTO [ctl].[BatchRun] (PipelineID, SourceDatabase, TargetDatabase, Status, TriggerSource, StartedAtUtc)
            VALUES (@pid, 'DE_FOOD_SOURCE_DEV', 'DE_FOOD_DW_TEST', 'Running', 'Test', DATEADD(HOUR, -3, SYSUTCDATETIME()));
            """
        )
        ctl_conn.commit()
        cur.close()

    import os
    env = os.environ.copy()
    env["ETL_ALERTS_ENABLED"] = "false"
    env["ETL_ALERT_AUDIT_LOG"] = str(audit_path)
    env["ETL_ALERT_DEDUP_STATE"] = str(dedup_path)
    env["ETL_ALERT_DEDUP_SECONDS"] = "3600"

    r1 = subprocess.run(
        [sys.executable, str(HEALTH_CLI), "--env", "test", "--format", "json", "--dispatch-alerts"],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert r1.returncode == 2
    p1 = json.loads(r1.stdout)
    assert p1["status"] == "CRITICAL"
    assert p1["alert_results"][0]["status"] == "DELIVERED"

    r2 = subprocess.run(
        [sys.executable, str(HEALTH_CLI), "--env", "test", "--format", "json", "--dispatch-alerts"],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert r2.returncode == 2
    p2 = json.loads(r2.stdout)
    assert p2["alert_results"][0]["status"] == "SUPPRESSED"
    assert audit_path.exists()
    assert dedup_path.exists()
