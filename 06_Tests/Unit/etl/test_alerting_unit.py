"""Offline unit tests for the provider-independent ETL alerting framework."""

from __future__ import annotations

import json
import sys
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import MagicMock, patch

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.exceptions import ConcurrencyLockError, DataQualityError, SafetyAbortError
from src.etl.monitoring.alerts import (
    AlertAdapter,
    AlertConfig,
    AlertDispatcher,
    AlertEvent,
    LoggingAlertAdapter,
    SmtpAlertAdapter,
    WebhookAlertAdapter,
    build_alert_from_etl_failure,
    build_alert_from_health_report,
    build_configured_dispatcher,
    safe_dispatch_alert,
)
from src.etl.monitoring.health import HealthReport, LastBatchSummary


class _FlakyAdapter(AlertAdapter):
    name = "flaky"

    def __init__(self, fail_times: int, message: str = "Transient failure") -> None:
        self.fail_times = fail_times
        self.message = message
        self.calls = 0

    def send(self, event: AlertEvent, *, timeout_seconds: float) -> None:  # noqa: ARG002
        self.calls += 1
        if self.calls <= self.fail_times:
            raise RuntimeError(f"{self.message} #{self.calls}")


def _sample_report(status: str = "CRITICAL") -> HealthReport:
    return HealthReport(
        env="test",
        pipeline_code="ETL_FOODSERVICE_DW",
        checked_at_utc=datetime(2027, 1, 1, 2, 0, 0, tzinfo=timezone.utc),
        status=status,  # type: ignore[arg-type]
        exit_code=0 if status == "HEALTHY" else (1 if status == "WARNING" else 2),
        reasons=["Stale Running batch(es): [42]"] if status != "HEALTHY" else ["All healthy"],
        stale_running_batch_ids=[42] if status == "CRITICAL" else [],
        consecutive_failures=2 if status == "CRITICAL" else 0,
        last_batch=LastBatchSummary(
            batch_id=42,
            status="Failed" if status != "HEALTHY" else "Succeeded",
            started_at_utc=datetime(2027, 1, 1, 1, 0, 0),
        ),
        dq_failures_last_batch=1 if status == "CRITICAL" else 0,
    )


def test_healthy_report_produces_no_alert():
    assert build_alert_from_health_report(_sample_report("HEALTHY")) is None


def test_health_report_populates_categories():
    event = build_alert_from_health_report(_sample_report("CRITICAL"))
    assert event is not None
    assert event.severity == "CRITICAL"
    assert "STALE_BATCH" in event.details["categories"]
    assert "CONSECUTIVE_FAILURES" in event.details["categories"]
    assert "DQ_OR_RECONCILIATION" in event.details["categories"]


def test_disabled_config_skips_external_adapters_and_logs_local(tmp_path: Path):
    audit_file = tmp_path / "alert_audit.jsonl"
    local = LoggingAlertAdapter()
    external = _FlakyAdapter(fail_times=0)
    cfg = AlertConfig(enabled=False, audit_log_path=audit_file)
    dispatcher = AlertDispatcher(cfg, adapters=[local, external])

    event = build_alert_from_health_report(_sample_report("CRITICAL"))
    assert event is not None
    results = dispatcher.dispatch(event)

    assert results[0].status == "DELIVERED"
    assert results[1].status == "SKIPPED_DISABLED"
    assert external.calls == 0
    assert len(local.events) == 1
    lines = audit_file.read_text(encoding="utf-8").strip().splitlines()
    assert len(lines) == 2
    assert json.loads(lines[1])["status"] == "SKIPPED_DISABLED"


def test_dedup_suppression_window_blocks_duplicate_alerts():
    now = [100.0]
    local = LoggingAlertAdapter()
    cfg = AlertConfig(enabled=True, dedup_window_seconds=300)
    dispatcher = AlertDispatcher(cfg, adapters=[local], clock_fn=lambda: now[0])

    event = build_alert_from_health_report(_sample_report("WARNING"))
    assert event is not None

    r1 = dispatcher.dispatch(event)
    assert r1[0].status == "DELIVERED"

    now[0] = 200.0
    r2 = dispatcher.dispatch(event)
    assert r2[0].status == "SUPPRESSED"
    assert len(local.events) == 1

    now[0] = 401.0
    r3 = dispatcher.dispatch(event)
    assert r3[0].status == "DELIVERED"
    assert len(local.events) == 2


def test_persistent_dedup_survives_new_dispatcher_and_corrupt_state(tmp_path: Path):
    state_file = tmp_path / "dedup.json"
    now = [1000.0]
    event = build_alert_from_health_report(_sample_report("CRITICAL"))
    assert event is not None

    cfg = AlertConfig(enabled=True, dedup_window_seconds=300, dedup_state_path=state_file)
    d1 = AlertDispatcher(cfg, adapters=[LoggingAlertAdapter()], clock_fn=lambda: now[0])
    assert d1.dispatch(event)[0].status == "DELIVERED"
    assert state_file.exists()

    # Second process/dispatcher instance reads persisted dedup state
    now[0] = 1100.0
    l2 = LoggingAlertAdapter()
    d2 = AlertDispatcher(cfg, adapters=[l2], clock_fn=lambda: now[0])
    assert d2.dispatch(event)[0].status == "SUPPRESSED"
    assert len(l2.events) == 0

    # Corrupt state file degrades gracefully instead of crashing
    state_file.write_text("{not valid json", encoding="utf-8")
    l3 = LoggingAlertAdapter()
    d3 = AlertDispatcher(cfg, adapters=[l3], clock_fn=lambda: now[0])
    assert d3.dispatch(event)[0].status == "DELIVERED"
    assert len(l3.events) == 1


def test_retry_backoff_and_credential_scrubbing_in_audit(tmp_path: Path):
    audit_file = tmp_path / "audit.jsonl"
    flaky = _FlakyAdapter(fail_times=2)
    sleeps: list[float] = []
    cfg = AlertConfig(enabled=True, max_retries=2, retry_backoff_seconds=0.5, audit_log_path=audit_file)
    dispatcher = AlertDispatcher(cfg, adapters=[flaky], sleep_fn=sleeps.append)

    event = build_alert_from_health_report(_sample_report("CRITICAL"))
    assert event is not None
    res = dispatcher.dispatch(event)

    assert res[0].status == "DELIVERED"
    assert res[0].attempts == 3
    assert sleeps == [0.5, 1.0]

    always_fail = _FlakyAdapter(fail_times=5, message="login failed PWD=SuperSecretValue")
    d2 = AlertDispatcher(cfg, adapters=[always_fail], sleep_fn=lambda _: None)
    r2 = d2.dispatch(event)
    assert r2[0].status == "FAILED"
    assert r2[0].attempts == 3
    assert "SuperSecretValue" not in (r2[0].error or "")
    assert "***REDACTED***" in (r2[0].error or "")
    assert "SuperSecretValue" not in audit_file.read_text(encoding="utf-8")


def test_unconfigured_external_adapters_fail_fast_without_secrets():
    event = build_alert_from_health_report(_sample_report("WARNING"))
    assert event is not None

    wh = WebhookAlertAdapter(url="")
    with pytest.raises(ValueError, match="ETL_ALERT_WEBHOOK_URL"):
        wh.send(event, timeout_seconds=5.0)

    smtp = SmtpAlertAdapter(host="", sender="", recipients=[])
    with pytest.raises(ValueError, match="SMTP"):
        smtp.send(event, timeout_seconds=5.0)


def test_webhook_adapter_mocked_success_and_http_error():
    event = build_alert_from_health_report(_sample_report("CRITICAL"))
    assert event is not None
    wh = WebhookAlertAdapter(url="https://example.invalid/webhook")

    mock_resp = MagicMock()
    mock_resp.status = 200
    mock_resp.__enter__.return_value = mock_resp
    mock_resp.__exit__.return_value = False

    with patch("src.etl.monitoring.alerts.urllib.request.urlopen", return_value=mock_resp) as mock_open:
        wh.send(event, timeout_seconds=7.5)
        assert mock_open.call_count == 1
        req_arg = mock_open.call_args.args[0]
        assert req_arg.full_url == "https://example.invalid/webhook"
        assert mock_open.call_args.kwargs["timeout"] == 7.5
        body = json.loads(req_arg.data.decode("utf-8"))
        assert body["severity"] == "CRITICAL"
        assert body["pipeline_code"] == "ETL_FOODSERVICE_DW"

    mock_resp.status = 502
    with patch("src.etl.monitoring.alerts.urllib.request.urlopen", return_value=mock_resp):
        with pytest.raises(RuntimeError, match="HTTP 502"):
            wh.send(event, timeout_seconds=7.5)


def test_smtp_adapter_mocked_tls_login_and_send(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("ETL_ALERT_SMTP_USER", "etl-mailer")
    monkeypatch.setenv("ETL_ALERT_SMTP_PASSWORD", "test-only-placeholder")
    event = build_alert_from_health_report(_sample_report("WARNING"))
    assert event is not None

    smtp = SmtpAlertAdapter(
        host="smtp.example.invalid",
        port=587,
        sender="etl@example.invalid",
        recipients=["oncall@example.invalid"],
    )
    mock_server = MagicMock()
    mock_server.__enter__.return_value = mock_server
    mock_server.__exit__.return_value = False

    with patch("src.etl.monitoring.alerts.smtplib.SMTP", return_value=mock_server) as mock_smtp:
        smtp.send(event, timeout_seconds=9.0)
        mock_smtp.assert_called_once_with("smtp.example.invalid", 587, timeout=9.0)
        mock_server.starttls.assert_called_once()
        mock_server.login.assert_called_once_with("etl-mailer", "test-only-placeholder")
        mock_server.send_message.assert_called_once()
        sent_msg = mock_server.send_message.call_args.args[0]
        assert sent_msg["To"] == "oncall@example.invalid"
        assert "WARNING" in sent_msg["Subject"]


def test_build_alert_from_etl_failure_categories_and_full_reload_key():
    dq_inc = build_alert_from_etl_failure(
        env="test",
        pipeline_code="ETL_FOODSERVICE_DW",
        exc=DataQualityError("Reconciliation mismatch"),
        batch_id=10,
        full_reload=False,
        error_code=54020,
        consecutive_failures=2,
        dq_failures=3,
    )
    dq_full = build_alert_from_etl_failure(
        env="test",
        pipeline_code="ETL_FOODSERVICE_DW",
        exc=DataQualityError("Reconciliation mismatch"),
        batch_id=11,
        full_reload=True,
        error_code=54020,
    )
    lock_ev = build_alert_from_etl_failure(
        env="test",
        pipeline_code="ETL_FOODSERVICE_DW",
        exc=ConcurrencyLockError("Stale Running batch"),
        error_code=54001,
    )
    safety_ev = build_alert_from_etl_failure(
        env="test",
        pipeline_code="ETL_FOODSERVICE_DW",
        exc=SafetyAbortError("Blocked DB PWD=abc123"),
        error_code=3,
    )

    assert dq_inc.details["category"] == "DQ_OR_RECONCILIATION"
    assert dq_inc.details["consecutive_failures"] == 2
    assert dq_inc.details["dq_failures"] == 3
    assert "(FULL RELOAD)" in dq_full.title
    assert dq_full.details["full_reload"] is True
    assert dq_full.dedup_key != dq_inc.dedup_key
    assert lock_ev.details["category"] == "STALE_OR_LOCK"
    assert safety_ev.details["category"] == "SAFETY_ABORT"
    assert "abc123" not in safety_ev.message


def test_build_configured_dispatcher_defaults_disabled(monkeypatch: pytest.MonkeyPatch, tmp_path: Path):
    monkeypatch.delenv("ETL_ALERTS_ENABLED", raising=False)
    monkeypatch.setenv("ETL_ALERT_WEBHOOK_URL", "https://example.invalid/hook")
    monkeypatch.setenv("ETL_ALERT_SMTP_HOST", "smtp.example.invalid")

    dispatcher = build_configured_dispatcher("test", log_dir=tmp_path)
    assert dispatcher.config.enabled is False
    names = [a.name for a in dispatcher.adapters]
    assert names == ["local_log", "webhook", "smtp"]

    event = build_alert_from_health_report(_sample_report("CRITICAL"))
    assert event is not None
    # No network calls occur when disabled
    with patch("src.etl.monitoring.alerts.urllib.request.urlopen") as mock_http, patch(
        "src.etl.monitoring.alerts.smtplib.SMTP"
    ) as mock_smtp:
        results = dispatcher.dispatch(event)
        assert mock_http.call_count == 0
        assert mock_smtp.call_count == 0
    assert [r.status for r in results] == ["DELIVERED", "SKIPPED_DISABLED", "SKIPPED_DISABLED"]


def test_safe_dispatch_alert_never_raises():
    dispatcher = MagicMock(spec=AlertDispatcher)
    dispatcher.dispatch.side_effect = OSError("disk full")
    mock_logger = MagicMock()
    event = build_alert_from_health_report(_sample_report("CRITICAL"))

    assert safe_dispatch_alert(dispatcher, event, logger=mock_logger) == []
    mock_logger.warning.assert_called_once()
