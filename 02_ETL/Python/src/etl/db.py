"""Role-scoped SQL Server connection manager with DB_NAME() and allow-list gates."""

from __future__ import annotations

from contextlib import contextmanager
from typing import Callable, Iterator
import pyodbc

from .config import (
    ALLOWED_DEV_CONTROL_DATABASES,
    ALLOWED_DEV_DW_DATABASES,
    ALLOWED_SOURCE_DATABASES,
    ALLOWED_TEST_CONTROL_DATABASES,
    ALLOWED_TEST_DW_DATABASES,
    ALLOWED_TEST_SOURCE_DATABASES,
    BLOCKED_ALWAYS_DATABASES_UPPER,
    ConnectionRole,
    EtlSettings,
)
from .exceptions import SafetyAbortError


def drain_cursor(cur: pyodbc.Cursor) -> None:
    """Drain all remaining SQL Server result sets so deferred errors always surface."""
    while cur.nextset():
        pass


def verify_database_gate(
    cur: pyodbc.Cursor,
    *,
    settings: EtlSettings,
    role: ConnectionRole,
    allow_write: bool,
) -> str:
    """Verify live DB_NAME() matches expected target and obeys strict role allow-lists."""
    expected_db = settings.database_for_role(role)
    cur.execute("SELECT DB_NAME();")
    row = cur.fetchone()
    drain_cursor(cur)
    actual_db = str(row[0]) if row else ""

    if actual_db != expected_db:
        raise SafetyAbortError(
            f"SAFETY ABORT: Connected database '{actual_db}' != expected '{expected_db}' for role '{role}'.",
            error_code=50002,
        )
    if actual_db.strip().upper() in BLOCKED_ALWAYS_DATABASES_UPPER:
        raise SafetyAbortError(
            f"SAFETY ABORT: Database '{actual_db}' is permanently blocked.",
            error_code=50003,
        )

    if role == "source":
        if allow_write:
            raise SafetyAbortError(
                "SAFETY ABORT: Source role is strictly read-only; write access refused.",
                error_code=50003,
            )
        allowed_src = (
            ALLOWED_TEST_SOURCE_DATABASES if settings.env == "test" else ALLOWED_SOURCE_DATABASES
        )
        if actual_db not in allowed_src:
            raise SafetyAbortError(
                f"SAFETY ABORT: Source database '{actual_db}' is not in {sorted(allowed_src)} for env='{settings.env}'.",
                error_code=50003,
            )
    elif role == "dw":
        allowed = (
            ALLOWED_TEST_DW_DATABASES
            if settings.env == "test"
            else ALLOWED_DEV_DW_DATABASES
        )
        if actual_db not in allowed:
            raise SafetyAbortError(
                f"SAFETY ABORT: DW database '{actual_db}' not permitted for env='{settings.env}'.",
                error_code=50003,
            )
        if allow_write and settings.env == "dev" and not settings.allow_production_writes:
            raise SafetyAbortError(
                "SAFETY ABORT: Writes to DE_FOOD_DW require explicit allow_production_writes=True.",
                error_code=50003,
            )
    elif role == "control":
        allowed = (
            ALLOWED_TEST_CONTROL_DATABASES
            if settings.env == "test"
            else ALLOWED_DEV_CONTROL_DATABASES
        )
        if actual_db not in allowed:
            raise SafetyAbortError(
                f"SAFETY ABORT: Control database '{actual_db}' not permitted for env='{settings.env}'.",
                error_code=50003,
            )
        if allow_write and settings.env == "dev" and not settings.allow_production_writes:
            raise SafetyAbortError(
                "SAFETY ABORT: Writes to DE_FOOD_CONTROL require explicit allow_production_writes=True.",
                error_code=50003,
            )

    return actual_db


class DatabaseConnectionManager:
    """Opens verified, role-scoped ODBC connections for source, DW, and Control DBs."""

    def __init__(
        self,
        settings: EtlSettings,
        *,
        connector: Callable[..., pyodbc.Connection] = pyodbc.connect,
    ) -> None:
        self.settings = settings
        self._connector = connector

    @contextmanager
    def connect(
        self,
        role: ConnectionRole,
        *,
        allow_write: bool = False,
        autocommit: bool = False,
    ) -> Iterator[pyodbc.Connection]:
        if role == "source" and allow_write:
            raise SafetyAbortError(
                "SAFETY ABORT: Source connections are strictly read-only.",
                error_code=50003,
            )
        if (
            allow_write
            and role in ("dw", "control")
            and self.settings.env == "dev"
            and not self.settings.allow_production_writes
        ):
            raise SafetyAbortError(
                f"SAFETY ABORT: Production write to '{self.settings.database_for_role(role)}' is blocked.",
                error_code=50003,
            )

        conn_str = self.settings.build_odbc_connection_string(role)
        conn = self._connector(
            conn_str,
            autocommit=autocommit,
            timeout=self.settings.connection_timeout_seconds,
        )
        try:
            conn.timeout = self.settings.command_timeout_seconds
            cur = conn.cursor()
            try:
                cur.execute("SET ANSI_NULLS ON; SET QUOTED_IDENTIFIER ON; SET XACT_ABORT ON;")
                drain_cursor(cur)
                verify_database_gate(cur, settings=self.settings, role=role, allow_write=allow_write)
            finally:
                try:
                    cur.close()
                except Exception:
                    pass
            if not autocommit:
                conn.commit()
            yield conn
        except Exception:
            if not autocommit:
                try:
                    conn.rollback()
                except Exception:
                    pass
            raise
        finally:
            try:
                conn.close()
            except Exception:
                pass
