"""Provider-independent ETL alerting framework.

Safety invariants:
  - Disabled for external delivery by default (only LoggingAlertAdapter active unless
    explicitly enabled with an approved destination via environment variables).
  - Zero hardcoded secrets, tokens, URLs, or email addresses.
  - Bounded retries/timeouts, duplicate-alert suppression window, and JSONL audit trail.
"""

from __future__ import annotations

import hashlib
import json
import os
import smtplib
import time
import urllib.request
from abc import ABC, abstractmethod
from datetime import datetime, timezone
from email.message import EmailMessage
from pathlib import Path
from typing import Any, Callable, Literal
from pydantic import BaseModel, Field

from ..exceptions import ConcurrencyLockError, DataQualityError, SafetyAbortError
from ..logging_config import _scrub_text
from .health import HealthReport

AlertSeverity = Literal["INFO", "WARNING", "CRITICAL"]
AlertCategory = Literal[
    "HEALTH_WARNING",
    "HEALTH_CRITICAL",
    "DQ_OR_RECONCILIATION",
    "STALE_OR_LOCK",
    "SAFETY_ABORT",
    "ETL_FAILURE",
]


class AlertEvent(BaseModel):
    """Canonical provider-independent alert payload."""

    event_id: str
    dedup_key: str
    severity: AlertSeverity
    title: str
    message: str
    env: str
    pipeline_code: str
    created_at_utc: datetime = Field(default_factory=lambda: datetime.now(timezone.utc))
    details: dict[str, Any] = Field(default_factory=dict)


class AlertDeliveryResult(BaseModel):
    adapter: str
    status: Literal["DELIVERED", "SUPPRESSED", "SKIPPED_DISABLED", "FAILED"]
    attempts: int = 0
    error: str | None = None
    event_id: str
    dedup_key: str
    timestamp_utc: datetime = Field(default_factory=lambda: datetime.now(timezone.utc))


class AlertConfig(BaseModel):
    """Environment-driven alert configuration (defaults strictly safe / disabled)."""

    enabled: bool = False
    dedup_window_seconds: int = Field(default=3600, ge=0, le=86400)
    max_retries: int = Field(default=2, ge=0, le=5)
    retry_backoff_seconds: float = Field(default=0.5, ge=0.0, le=30.0)
    timeout_seconds: float = Field(default=10.0, gt=0.0, le=60.0)
    audit_log_path: Path | None = None
    dedup_state_path: Path | None = None

    @classmethod
    def from_env(
        cls,
        *,
        default_audit_log: Path | None = None,
        default_dedup_state: Path | None = None,
    ) -> "AlertConfig":
        raw_enabled = os.getenv("ETL_ALERTS_ENABLED", "false").strip().lower()
        audit_raw = os.getenv("ETL_ALERT_AUDIT_LOG", "").strip()
        dedup_raw = os.getenv("ETL_ALERT_DEDUP_STATE", "").strip()
        audit_path = Path(audit_raw) if audit_raw else default_audit_log
        dedup_path = Path(dedup_raw) if dedup_raw else default_dedup_state
        return cls(
            enabled=raw_enabled in ("1", "true", "yes"),
            dedup_window_seconds=int(os.getenv("ETL_ALERT_DEDUP_SECONDS", "3600")),
            max_retries=int(os.getenv("ETL_ALERT_MAX_RETRIES", "2")),
            timeout_seconds=float(os.getenv("ETL_ALERT_TIMEOUT_SECONDS", "10.0")),
            audit_log_path=audit_path,
            dedup_state_path=dedup_path,
        )


def _health_categories(report: HealthReport) -> list[str]:
    cats: list[str] = []
    if report.stale_running_batch_ids:
        cats.append("STALE_BATCH")
    if report.consecutive_failures >= 2:
        cats.append("CONSECUTIVE_FAILURES")
    elif report.last_batch is not None and report.last_batch.status == "Failed":
        cats.append("BATCH_FAILED")
    if report.dq_failures_last_batch > 0:
        cats.append("DQ_OR_RECONCILIATION")
    if report.max_watermark_lag_hours is not None and report.max_watermark_lag_hours > 26.0:
        cats.append("WATERMARK_LAG")
    if report.otif_report is not None and float(report.otif_report.unknown_otif_pct) > 20.0:
        cats.append("UNKNOWN_OTIF")
    return cats


def build_alert_from_health_report(report: HealthReport) -> AlertEvent | None:
    """Convert a WARNING or CRITICAL HealthReport into a deterministic AlertEvent."""
    if report.status == "HEALTHY":
        return None
    severity: AlertSeverity = "CRITICAL" if report.status == "CRITICAL" else "WARNING"
    reason_text = "; ".join(report.reasons) if report.reasons else report.status
    categories = _health_categories(report)
    dedup_raw = f"{report.env}|{report.pipeline_code}|{severity}|{reason_text}"
    dedup_key = hashlib.sha256(dedup_raw.encode("utf-8")).hexdigest()[:24]
    event_id = hashlib.sha256(
        f"{dedup_key}|{report.checked_at_utc.isoformat()}".encode("utf-8")
    ).hexdigest()[:16]
    return AlertEvent(
        event_id=event_id,
        dedup_key=dedup_key,
        severity=severity,
        title=f"[{report.env.upper()}] {report.pipeline_code} ETL Health: {severity}",
        message=reason_text,
        env=report.env,
        pipeline_code=report.pipeline_code,
        created_at_utc=report.checked_at_utc,
        details={
            "category": "HEALTH_CRITICAL" if severity == "CRITICAL" else "HEALTH_WARNING",
            "categories": categories,
            "exit_code": report.exit_code,
            "failed_batches_24h": report.failed_batches_24h,
            "consecutive_failures": report.consecutive_failures,
            "stale_running_batch_ids": report.stale_running_batch_ids,
            "max_watermark_lag_hours": report.max_watermark_lag_hours,
            "dq_failures_last_batch": report.dq_failures_last_batch,
        },
    )


def build_alert_from_etl_failure(
    *,
    env: str,
    pipeline_code: str,
    exc: BaseException,
    batch_id: int | None = None,
    full_reload: bool = False,
    error_code: int | None = None,
    consecutive_failures: int = 0,
    stale_running_batch_ids: list[int] | None = None,
    dq_failures: int = 0,
    checked_at_utc: datetime | None = None,
) -> AlertEvent:
    """Build a structured AlertEvent from an ETL runtime, DQ/recon, lock, or full-reload failure."""
    ts = checked_at_utc or datetime.now(timezone.utc)
    if isinstance(exc, DataQualityError):
        category: AlertCategory = "DQ_OR_RECONCILIATION"
    elif isinstance(exc, ConcurrencyLockError):
        category = "STALE_OR_LOCK"
    elif isinstance(exc, SafetyAbortError):
        category = "SAFETY_ABORT"
    else:
        category = "ETL_FAILURE"

    severity: AlertSeverity = "CRITICAL"
    mode_tag = " (FULL RELOAD)" if full_reload else ""
    safe_msg = _scrub_text(str(exc))
    dedup_raw = f"{env}|{pipeline_code}|{category}|full_reload={full_reload}|code={error_code}"
    dedup_key = hashlib.sha256(dedup_raw.encode("utf-8")).hexdigest()[:24]
    event_id = hashlib.sha256(
        f"{dedup_key}|{batch_id}|{ts.isoformat()}".encode("utf-8")
    ).hexdigest()[:16]

    details: dict[str, Any] = {
        "category": category,
        "exception_type": type(exc).__name__,
        "batch_id": batch_id,
        "full_reload": full_reload,
        "error_code": error_code,
        "consecutive_failures": consecutive_failures,
        "stale_running_batch_ids": stale_running_batch_ids or [],
        "dq_failures": dq_failures,
    }
    return AlertEvent(
        event_id=event_id,
        dedup_key=dedup_key,
        severity=severity,
        title=f"[{env.upper()}] {pipeline_code} ETL {category}{mode_tag}: {severity}",
        message=safe_msg,
        env=env,
        pipeline_code=pipeline_code,
        created_at_utc=ts,
        details=details,
    )


class AlertAdapter(ABC):
    name: str

    @abstractmethod
    def send(self, event: AlertEvent, *, timeout_seconds: float) -> None:
        """Deliver alert or raise an exception on failure."""


class LoggingAlertAdapter(AlertAdapter):
    """Safe local adapter that records alerts into an in-memory buffer and optional callback."""

    name = "local_log"

    def __init__(self, sink: Callable[[dict[str, Any]], None] | None = None) -> None:
        self.sink = sink
        self.events: list[AlertEvent] = []

    def send(self, event: AlertEvent, *, timeout_seconds: float) -> None:  # noqa: ARG002
        self.events.append(event)
        if self.sink is not None:
            self.sink(event.model_dump(mode="json"))


class WebhookAlertAdapter(AlertAdapter):
    """HTTP / Microsoft Teams webhook adapter using env-supplied URL (no hardcoded secrets)."""

    name = "webhook"

    def __init__(self, url: str | None = None) -> None:
        self._url = (url if url is not None else os.getenv("ETL_ALERT_WEBHOOK_URL", "")).strip()

    def send(self, event: AlertEvent, *, timeout_seconds: float) -> None:
        if not self._url:
            raise ValueError("ETL_ALERT_WEBHOOK_URL is not configured.")
        if not self._url.lower().startswith(("https://", "http://")):
            raise ValueError("Webhook URL must use http:// or https://.")
        payload = {
            "title": event.title,
            "text": f"**{event.severity}** — {event.message}",
            "severity": event.severity,
            "env": event.env,
            "pipeline_code": event.pipeline_code,
            "event_id": event.event_id,
            "details": event.details,
        }
        req = urllib.request.Request(
            self._url,
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout_seconds) as resp:
            if resp.status >= 400:
                raise RuntimeError(f"Webhook returned HTTP {resp.status}.")


class SmtpAlertAdapter(AlertAdapter):
    """SMTP email adapter reading all connection settings and credentials from env vars."""

    name = "smtp"

    def __init__(
        self,
        *,
        host: str | None = None,
        port: int | None = None,
        sender: str | None = None,
        recipients: list[str] | None = None,
    ) -> None:
        self._host = (host if host is not None else os.getenv("ETL_ALERT_SMTP_HOST", "")).strip()
        self._port = port if port is not None else int(os.getenv("ETL_ALERT_SMTP_PORT", "587"))
        self._sender = (sender if sender is not None else os.getenv("ETL_ALERT_SMTP_FROM", "")).strip()
        raw_rcpt = os.getenv("ETL_ALERT_SMTP_TO", "")
        self._recipients = (
            recipients
            if recipients is not None
            else [r.strip() for r in raw_rcpt.split(",") if r.strip()]
        )

    def send(self, event: AlertEvent, *, timeout_seconds: float) -> None:
        if not self._host or not self._sender or not self._recipients:
            raise ValueError("SMTP host, sender, and at least one recipient must be configured via env.")
        msg = EmailMessage()
        msg["Subject"] = event.title
        msg["From"] = self._sender
        msg["To"] = ", ".join(self._recipients)
        msg.set_content(f"Severity: {event.severity}\nPipeline: {event.pipeline_code}\nEnv: {event.env}\n\n{event.message}\n")
        user = os.getenv("ETL_ALERT_SMTP_USER", "").strip()
        password = os.getenv("ETL_ALERT_SMTP_PASSWORD", "")
        with smtplib.SMTP(self._host, self._port, timeout=timeout_seconds) as server:
            server.starttls()
            if user and password:
                server.login(user, password)
            server.send_message(msg)


class AlertDispatcher:
    """Dispatches alerts with duplicate suppression (in-memory & optional persistent), bounded retries, and JSONL audit trail."""

    def __init__(
        self,
        config: AlertConfig,
        adapters: list[AlertAdapter] | None = None,
        *,
        sleep_fn: Callable[[float], None] = time.sleep,
        clock_fn: Callable[[], float] = time.time,
    ) -> None:
        self.config = config
        self.adapters = adapters if adapters is not None else [LoggingAlertAdapter()]
        self._sleep = sleep_fn
        self._clock = clock_fn
        self._last_sent: dict[str, float] = self._load_dedup_state()

    def _load_dedup_state(self) -> dict[str, float]:
        path = self.config.dedup_state_path
        if path is None or not path.exists():
            return {}
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                return {str(k): float(v) for k, v in raw.items()}
        except Exception:  # noqa: BLE001
            return {}
        return {}

    def _save_dedup_state(self, now: float) -> None:
        path = self.config.dedup_state_path
        if path is None:
            return
        try:
            # Prune expired keys beyond the dedup window so state file stays small
            window = max(0, self.config.dedup_window_seconds)
            if window > 0:
                self._last_sent = {k: v for k, v in self._last_sent.items() if (now - v) < window}
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp_path = path.with_suffix(path.suffix + ".tmp")
            tmp_path.write_text(json.dumps(self._last_sent, indent=2), encoding="utf-8")
            os.replace(tmp_path, path)
        except Exception:  # noqa: BLE001
            # Dedup persistence failure must never crash alert dispatch or mask ETL errors
            pass

    def _record_audit(self, result: AlertDeliveryResult) -> None:
        if self.config.audit_log_path is None:
            return
        self.config.audit_log_path.parent.mkdir(parents=True, exist_ok=True)
        with self.config.audit_log_path.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(result.model_dump(mode="json")) + "\n")

    def dispatch(self, event: AlertEvent) -> list[AlertDeliveryResult]:
        now = self._clock()
        last = self._last_sent.get(event.dedup_key)
        is_duplicate = (
            last is not None
            and self.config.dedup_window_seconds > 0
            and (now - last) < self.config.dedup_window_seconds
        )
        results: list[AlertDeliveryResult] = []

        if is_duplicate:
            for adapter in self.adapters:
                res = AlertDeliveryResult(
                    adapter=adapter.name,
                    status="SUPPRESSED",
                    attempts=0,
                    event_id=event.event_id,
                    dedup_key=event.dedup_key,
                )
                self._record_audit(res)
                results.append(res)
            return results

        any_delivered = False
        for adapter in self.adapters:
            if not self.config.enabled and adapter.name != "local_log":
                res = AlertDeliveryResult(
                    adapter=adapter.name,
                    status="SKIPPED_DISABLED",
                    attempts=0,
                    event_id=event.event_id,
                    dedup_key=event.dedup_key,
                )
                self._record_audit(res)
                results.append(res)
                continue

            attempts = 0
            last_error: str | None = None
            delivered = False
            for attempt in range(self.config.max_retries + 1):
                attempts = attempt + 1
                try:
                    adapter.send(event, timeout_seconds=self.config.timeout_seconds)
                    delivered = True
                    any_delivered = True
                    break
                except Exception as exc:  # noqa: BLE001
                    last_error = _scrub_text(f"{type(exc).__name__}: {exc}")
                    if attempt < self.config.max_retries and self.config.retry_backoff_seconds > 0:
                        self._sleep(self.config.retry_backoff_seconds * (2**attempt))

            res = AlertDeliveryResult(
                adapter=adapter.name,
                status="DELIVERED" if delivered else "FAILED",
                attempts=attempts,
                error=None if delivered else last_error,
                event_id=event.event_id,
                dedup_key=event.dedup_key,
            )
            self._record_audit(res)
            results.append(res)

        if any_delivered:
            self._last_sent[event.dedup_key] = now
            self._save_dedup_state(now)
        return results


def build_configured_dispatcher(
    env: str,
    *,
    log_dir: Path | None = None,
    logger_sink: Callable[[dict[str, Any]], None] | None = None,
) -> AlertDispatcher:
    """Create an AlertDispatcher from environment variables (external delivery disabled by default)."""
    default_audit = (log_dir / f"alert_audit_{env}.jsonl") if log_dir is not None else None
    default_dedup = (log_dir / f"alert_dedup_{env}.json") if log_dir is not None else None
    cfg = AlertConfig.from_env(
        default_audit_log=default_audit,
        default_dedup_state=default_dedup,
    )
    adapters: list[AlertAdapter] = [LoggingAlertAdapter(sink=logger_sink)]
    if os.getenv("ETL_ALERT_WEBHOOK_URL", "").strip():
        adapters.append(WebhookAlertAdapter())
    if os.getenv("ETL_ALERT_SMTP_HOST", "").strip():
        adapters.append(SmtpAlertAdapter())
    return AlertDispatcher(cfg, adapters=adapters)


def safe_dispatch_alert(
    dispatcher: AlertDispatcher | None,
    event: AlertEvent | None,
    *,
    logger: Any = None,
) -> list[AlertDeliveryResult]:
    """Dispatch an alert without ever raising an exception that could hide an ETL failure."""
    if dispatcher is None or event is None:
        return []
    try:
        return dispatcher.dispatch(event)
    except Exception as exc:  # noqa: BLE001
        if logger is not None:
            try:
                logger.warning(
                    "Alert dispatch failed (suppressed to preserve original ETL outcome).",
                    step="ALERT",
                    error=_scrub_text(f"{type(exc).__name__}: {exc}"),
                )
            except Exception:  # noqa: BLE001
                pass
        return []
