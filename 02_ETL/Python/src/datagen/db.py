"""PyODBC connection management and strict DEV-only database safety gates."""

from __future__ import annotations

from contextlib import contextmanager
from typing import Iterator
import pyodbc

from config.settings import (
    ALLOWED_DEV_WRITE_DATABASES,
    BLOCKED_WRITE_DATABASES,
    DatabaseSettings,
)


def verify_target_database(cur: pyodbc.Cursor, expected_db: str, *, allow_write: bool) -> str:
    """Verify actual connected SQL Server DB_NAME() and enforce DEV-only write gate."""
    cur.execute("SELECT DB_NAME();")
    row = cur.fetchone()
    actual_db = str(row[0]) if row else ""
    if actual_db != expected_db:
        raise RuntimeError(
            f"SAFETY ABORT: Connected database '{actual_db}' != expected '{expected_db}'."
        )
    if allow_write:
        if actual_db in BLOCKED_WRITE_DATABASES or actual_db not in ALLOWED_DEV_WRITE_DATABASES:
            raise RuntimeError(
                f"SAFETY ABORT: Refusing write operations against '{actual_db}'. "
                f"Allowed write targets: {sorted(ALLOWED_DEV_WRITE_DATABASES)}."
            )
    return actual_db


@contextmanager
def open_connection(
    settings: DatabaseSettings | None = None,
    *,
    database: str = "DE_FOOD_SOURCE_DEV",
    allow_write: bool = False,
    autocommit: bool = False,
) -> Iterator[pyodbc.Connection]:
    """Open an ODBC Driver 18 connection with ANSI_NULLS/QUOTED_IDENTIFIER ON."""
    cfg = settings or DatabaseSettings()
    conn_str = cfg.build_odbc_connection_string(database=database)
    conn = pyodbc.connect(conn_str, autocommit=autocommit, timeout=15)
    try:
        cur = conn.cursor()
        cur.execute("SET ANSI_NULLS ON; SET QUOTED_IDENTIFIER ON;")
        verify_target_database(cur, expected_db=database, allow_write=allow_write)
        yield conn
    finally:
        conn.close()


def fetch_table_counts(cur: pyodbc.Cursor) -> dict[str, int]:
    """Return current row counts for all 22 operational tables."""
    cur.execute(
        """
        SELECT
            s.name + '.' + t.name AS tbl,
            (SELECT ISNULL(SUM(p.rows), 0)
             FROM sys.partitions p
             WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS row_cnt
        FROM sys.tables t
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name IN ('core', 'sales', 'procurement', 'inventory', 'logistics')
        ORDER BY 1;
        """
    )
    return {str(r[0]): int(r[1]) for r in cur.fetchall()}
