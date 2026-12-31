"""Typed exception hierarchy for the Phase 8B Python ETL framework."""

from __future__ import annotations


class EtlError(Exception):
    """Base exception for all ETL framework errors."""

    def __init__(self, message: str, *, error_code: int | None = None) -> None:
        super().__init__(message)
        self.error_code = error_code


class ConfigurationError(EtlError):
    """Invalid or incomplete ETL configuration (never retried)."""


class SafetyAbortError(EtlError):
    """Database identity, allow-list, or read-only safety gate violation (never retried)."""


class TransientDbError(EtlError):
    """Recoverable transient SQL Server / ODBC error eligible for bounded retry."""


class FatalDbError(EtlError):
    """Non-recoverable SQL Server error (constraints, syntax, custom THROW; never retried)."""


class DataQualityError(EtlError):
    """Blocking Error/Critical data quality or reconciliation failure (never retried)."""


class ConcurrencyLockError(EtlError):
    """Single-flight applock busy or stale Running batch detected."""


class FinalisationError(EtlError):
    """Error during atomic BatchRun/watermark finalisation or ambiguous commit inspection."""
