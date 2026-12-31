"""Structured JSON-lines logging with batch correlation and credential redaction."""

from __future__ import annotations

import json
import logging
import re
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

_REDACTED_KEYS = frozenset({"password", "pwd", "secret", "token", "connection_string", "conn_str"})
_PWD_VALUE_RE = re.compile(r"(?i)\b(PWD|PASSWORD)\s*=\s*[^;\s\"']+")


def _scrub_text(text: str) -> str:
    return _PWD_VALUE_RE.sub(r"\1=***REDACTED***", text)


def _sanitize_value(key: str, value: Any) -> Any:
    if any(tok in key.lower() for tok in _REDACTED_KEYS):
        return "***REDACTED***"
    if isinstance(value, str):
        return _scrub_text(value)
    if isinstance(value, dict):
        return {str(k): _sanitize_value(str(k), v) for k, v in value.items()}
    if isinstance(value, list):
        return [_sanitize_value(key, item) for item in value]
    if isinstance(value, tuple):
        return [_sanitize_value(key, item) for item in value]
    return value


class JsonLineFormatter(logging.Formatter):
    """Formats log records as single-line JSON with UTC timestamp and correlation fields."""

    def format(self, record: logging.LogRecord) -> str:
        payload: dict[str, Any] = {
            "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            "level": record.levelname,
            "logger": record.name,
            "message": _scrub_text(record.getMessage()),
        }
        extra_fields = getattr(record, "etl_fields", None)
        if isinstance(extra_fields, dict):
            for k, v in extra_fields.items():
                payload[k] = _sanitize_value(k, v)
        if record.exc_info:
            payload["exception"] = _scrub_text(self.formatException(record.exc_info))
        return json.dumps(payload, default=str)


class CorrelatedLogger:
    """Thin adapter injecting run_guid, batch_id, and env into every structured log entry."""

    def __init__(
        self,
        logger: logging.Logger,
        *,
        env: str,
        run_guid: str | None = None,
        batch_id: int | None = None,
    ) -> None:
        self._logger = logger
        self.env = env
        self.run_guid = run_guid
        self.batch_id = batch_id

    def with_batch(self, *, run_guid: str, batch_id: int) -> "CorrelatedLogger":
        return CorrelatedLogger(self._logger, env=self.env, run_guid=run_guid, batch_id=batch_id)

    def _emit(self, level: int, message: str, **fields: Any) -> None:
        merged: dict[str, Any] = {"env": self.env}
        if self.run_guid is not None:
            merged["run_guid"] = self.run_guid
        if self.batch_id is not None:
            merged["batch_id"] = self.batch_id
        merged.update(fields)
        self._logger.log(level, message, extra={"etl_fields": merged})

    def info(self, message: str, **fields: Any) -> None:
        self._emit(logging.INFO, message, **fields)

    def warning(self, message: str, **fields: Any) -> None:
        self._emit(logging.WARNING, message, **fields)

    def error(self, message: str, **fields: Any) -> None:
        self._emit(logging.ERROR, message, **fields)


def configure_etl_logging(
    *,
    env: str,
    log_dir: Path | None = None,
    level: int = logging.INFO,
    enable_file: bool = True,
) -> CorrelatedLogger:
    """Configure a structured JSON-lines logger for ETL execution."""
    logger_name = f"foodservice.etl.{env}"
    logger = logging.getLogger(logger_name)
    logger.setLevel(level)
    logger.propagate = False

    # Avoid duplicate handlers across repeated invocations
    for handler in list(logger.handlers):
        logger.removeHandler(handler)
        handler.close()

    formatter = JsonLineFormatter()
    stream_handler = logging.StreamHandler()
    stream_handler.setFormatter(formatter)
    logger.addHandler(stream_handler)

    if enable_file and log_dir is not None:
        log_dir.mkdir(parents=True, exist_ok=True)
        day_stamp = datetime.now(timezone.utc).strftime("%Y%m%d")
        file_path = log_dir / f"etl_{env}_{day_stamp}.jsonl"
        file_handler = logging.FileHandler(file_path, encoding="utf-8")
        file_handler.setFormatter(formatter)
        logger.addHandler(file_handler)

    return CorrelatedLogger(logger, env=env)
