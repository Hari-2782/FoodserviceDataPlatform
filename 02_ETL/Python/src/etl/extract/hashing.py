"""Deterministic canonical SHA-256 hashing for BINARY(32) staging RowHash columns."""

from __future__ import annotations

import hashlib
from datetime import date, datetime
from decimal import Decimal
from typing import Any, Iterable

_NULL_SENTINEL = "\x00<NULL>\x00"
_FIELD_SEP = "\x1f"


def normalize_hash_value(value: Any) -> str:
    """Convert a Python/ODBC column value to a canonical, type-stable string for hashing."""
    if value is None:
        return _NULL_SENTINEL
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, Decimal):
        # Normalize -0.000 to 0 and strip trailing fractional zeros so Decimal('10.00') == Decimal('10.0000')
        normalized = value.normalize()
        if normalized == Decimal(0):
            return "0"
        return format(normalized, "f")
    if isinstance(value, datetime):
        return value.isoformat(timespec="milliseconds")
    if isinstance(value, date):
        return value.isoformat()
    if isinstance(value, (bytes, bytearray)):
        return bytes(value).hex()
    return str(value)


def compute_row_hash(values: Iterable[Any]) -> bytes:
    """Compute a 32-byte SHA-256 digest matching SQL Server BINARY(32)."""
    canonical = _FIELD_SEP.join(normalize_hash_value(v) for v in values)
    return hashlib.sha256(canonical.encode("utf-8")).digest()
