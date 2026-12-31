"""Deterministic SQL watermark predicate builders and monotonic watermark merge helpers."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Any

from ..models import WatermarkState


@dataclass(frozen=True)
class WatermarkPredicate:
    """Parameterized SQL WHERE clause fragment and bound parameter tuple."""

    sql: str
    params: tuple[Any, ...]


def build_composite_predicate(
    wm: WatermarkState,
    *,
    ts_expr: str,
    pk_expr: str,
    full_reload: bool = False,
) -> WatermarkPredicate:
    """Build a COMPOSITE_TS_PK WHERE predicate honoring LookbackSeconds and initial full load."""
    if full_reload or wm.last_watermark_utc is None:
        return WatermarkPredicate(sql="1 = 1", params=())

    if wm.lookback_seconds > 0:
        cutoff = wm.last_watermark_utc - timedelta(seconds=wm.lookback_seconds)
        return WatermarkPredicate(sql=f"({ts_expr} >= ?)", params=(cutoff,))

    last_pk = wm.last_secondary_key if wm.last_secondary_key is not None else -9223372036854775808
    return WatermarkPredicate(
        sql=f"(({ts_expr} > ?) OR ({ts_expr} = ? AND {pk_expr} > ?))",
        params=(wm.last_watermark_utc, wm.last_watermark_utc, last_pk),
    )


def build_monotonic_pk_predicate(
    wm: WatermarkState,
    *,
    pk_expr: str,
    full_reload: bool = False,
) -> WatermarkPredicate:
    """Build a MONOTONIC_PK WHERE predicate for append-only ledgers (e.g. InventoryTransaction)."""
    if full_reload or wm.last_secondary_key is None:
        return WatermarkPredicate(sql="1 = 1", params=())
    return WatermarkPredicate(sql=f"({pk_expr} > ?)", params=(wm.last_secondary_key,))


def merge_composite_watermark(
    prior_ts: datetime | None,
    prior_pk: int | None,
    observed_ts: datetime | None,
    observed_pk: int | None,
) -> tuple[datetime | None, int | None]:
    """Return the lexicographically greater (ts, pk) pair so lookback windows never regress."""
    if observed_ts is None or observed_pk is None:
        return prior_ts, prior_pk
    if prior_ts is None:
        return observed_ts, observed_pk
    if observed_ts > prior_ts:
        return observed_ts, observed_pk
    if observed_ts == prior_ts:
        effective_prior_pk = prior_pk if prior_pk is not None else -9223372036854775808
        return observed_ts, max(effective_prior_pk, observed_pk)
    return prior_ts, prior_pk


def merge_monotonic_watermark(prior_pk: int | None, observed_pk: int | None) -> int | None:
    """Return the monotonically non-decreasing PK watermark."""
    if observed_pk is None:
        return prior_pk
    if prior_pk is None:
        return observed_pk
    return max(prior_pk, observed_pk)
