"""Transient-error classification and bounded exponential-backoff retry helper."""

from __future__ import annotations

import re
import time
from typing import Callable, TypeVar

from .config import RetryPolicy
from .exceptions import (
    ConcurrencyLockError,
    ConfigurationError,
    DataQualityError,
    FatalDbError,
    FinalisationError,
    SafetyAbortError,
    TransientDbError,
)
from .logging_config import CorrelatedLogger

T = TypeVar("T")

TRANSIENT_SQLSTATES: frozenset[str] = frozenset({"08S01", "08001", "40001", "HYT00", "HYT01"})
TRANSIENT_SQL_ERRORS: frozenset[int] = frozenset({-2, 1205, 1222, 40501, 40613})
NON_RETRYABLE_SQL_ERRORS: frozenset[int] = frozenset(
    {207, 208, 229, 262, 515, 547, 2601, 2627, 8115, 8152}
)

_SQL_ERR_RE = re.compile(r"\((-?\d{1,6})\)")


def extract_sql_error_code(exc: BaseException) -> int | None:
    """Extract SQL Server native error number from a pyodbc exception if present.

    SQL Server ODBC messages place the native error code near the end of the message
    (e.g. '... VARCHAR(1205) ... (547) (SQLExecDirectW)'), so we select the last
    matching native error integer rather than the first parenthesized number.
    """
    msg = " ".join(str(a) for a in getattr(exc, "args", (str(exc),)))
    candidates = [int(m.group(1)) for m in _SQL_ERR_RE.finditer(msg)]
    valid = [code for code in candidates if code > 0 or code == -2]
    if valid:
        return valid[-1]
    return None


def is_transient_error(exc: BaseException) -> bool:
    """Return True strictly for recoverable transient ODBC/SQL Server errors."""
    if isinstance(
        exc,
        (
            SafetyAbortError,
            ConfigurationError,
            DataQualityError,
            FatalDbError,
            ConcurrencyLockError,
            FinalisationError,
        ),
    ):
        return False
    if isinstance(exc, TransientDbError):
        return True

    args = getattr(exc, "args", ())
    sqlstate = str(args[0]).upper() if args else ""
    err_code = extract_sql_error_code(exc)

    if err_code is not None:
        if err_code in NON_RETRYABLE_SQL_ERRORS or 50000 <= err_code <= 59999:
            return False
        if err_code in TRANSIENT_SQL_ERRORS:
            return True

    if sqlstate in TRANSIENT_SQLSTATES:
        return True

    msg_lower = str(exc).lower()
    if any(
        needle in msg_lower
        for needle in (
            "communication link failure",
            "deadlock victim",
            "login timeout expired",
            "query timeout expired",
            "tcp provider",
        )
    ):
        return True
    return False


def run_with_retry(
    operation: Callable[[], T],
    policy: RetryPolicy,
    *,
    operation_name: str,
    logger: CorrelatedLogger | None = None,
    on_retry: Callable[[int, BaseException], None] | None = None,
    sleep_fn: Callable[[float], None] = time.sleep,
) -> T:
    """Execute operation with bounded retry strictly for transient errors."""
    attempt = 0
    while True:
        attempt += 1
        try:
            return operation()
        except Exception as exc:
            if not is_transient_error(exc) or attempt >= policy.max_attempts:
                raise
            delay = policy.backoff_seconds[min(attempt - 1, len(policy.backoff_seconds) - 1)]
            if logger is not None:
                logger.warning(
                    "Transient error encountered; retrying operation.",
                    step=operation_name,
                    attempt=attempt,
                    max_attempts=policy.max_attempts,
                    backoff_seconds=delay,
                    error=str(exc),
                )
            if on_retry is not None:
                on_retry(attempt, exc)
            sleep_fn(delay)
