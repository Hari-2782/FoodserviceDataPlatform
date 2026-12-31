"""Offline unit tests for Phase 8B.3 hashing, watermark predicates, specs, and staging row prep."""

from __future__ import annotations

import sys
from datetime import date, datetime, timedelta
from decimal import Decimal
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.extract.hashing import compute_row_hash, normalize_hash_value
from src.etl.extract.specs import ALL_STAGING_TARGETS, get_target_specs
from src.etl.extract.watermark_sql import (
    build_composite_predicate,
    build_monotonic_pk_predicate,
    merge_composite_watermark,
    merge_monotonic_watermark,
)
from src.etl.models import WatermarkState
from src.etl.stage.loader import _build_where_clause, _prepare_staging_row


def _make_wm(
    *,
    watermark_id: int = 1,
    schema: str = "sales",
    table: str = "SalesOrderLine",
    strategy: str = "COMPOSITE_TS_PK",
    last_ts: datetime | None = None,
    last_pk: int | None = None,
    lookback: int = 300,
) -> WatermarkState:
    return WatermarkState(
        watermark_id=watermark_id,
        pipeline_id=1,
        source_database="DE_FOOD_SOURCE_DEV",
        source_schema=schema,
        source_table=table,
        extraction_strategy=strategy,  # type: ignore[arg-type]
        last_watermark_utc=last_ts,
        last_secondary_key=last_pk,
        lookback_seconds=lookback,
    )


def test_hashing_determinism_null_vs_empty_and_decimal_scale():
    h1 = compute_row_hash(["PRD-001", Decimal("10.50"), True, date(2026, 12, 31), None])
    h2 = compute_row_hash(["PRD-001", Decimal("10.5000"), True, date(2026, 12, 31), None])
    assert len(h1) == 32
    assert h1 == h2

    # NULL must hash differently from empty string
    assert compute_row_hash(["A", None]) != compute_row_hash(["A", ""])
    # Negative zero equals zero
    assert normalize_hash_value(Decimal("-0.000")) == "0"
    assert normalize_hash_value(True) == "1"
    assert normalize_hash_value(False) == "0"


def test_registry_covers_all_10_staging_tables_and_all_14_watermarks():
    specs = get_target_specs()
    assert len(specs) == 10
    assert len({s.staging_table for s in specs}) == 10

    wm_keys: set[tuple[str, str]] = set()
    for spec in specs:
        wm_keys.add(spec.primary_watermark_key)
        if spec.header_watermark_key is not None:
            wm_keys.add(spec.header_watermark_key)
        sql = spec.build_insert_sql()
        assert sql.startswith(f"INSERT INTO {spec.staging_table} (")
        assert sql.count("?") == len(spec.insert_columns)

    assert len(wm_keys) == 14
    assert ("inventory", "InventoryTransaction") in wm_keys
    assert ("logistics", "Delivery") in wm_keys
    assert ("logistics", "DeliveryLine") in wm_keys


def test_composite_predicate_initial_lookback_and_zero_lookback():
    ts = datetime(2026, 12, 31, 10, 0, 0)

    # Initial load -> 1 = 1
    p_init = build_composite_predicate(_make_wm(last_ts=None, last_pk=None), ts_expr="t.ModifiedAtUtc", pk_expr="t.ID")
    assert p_init.sql == "1 = 1" and p_init.params == ()

    # Lookback 300s -> ModifiedAtUtc >= ts - 300s
    p_lb = build_composite_predicate(_make_wm(last_ts=ts, last_pk=42, lookback=300), ts_expr="t.ModifiedAtUtc", pk_expr="t.ID")
    assert p_lb.sql == "(t.ModifiedAtUtc >= ?)"
    assert p_lb.params == (ts - timedelta(seconds=300),)

    # Zero lookback -> exact composite tie-break
    p_zero = build_composite_predicate(_make_wm(last_ts=ts, last_pk=42, lookback=0), ts_expr="t.ModifiedAtUtc", pk_expr="t.ID")
    assert p_zero.sql == "((t.ModifiedAtUtc > ?) OR (t.ModifiedAtUtc = ? AND t.ID > ?))"
    assert p_zero.params == (ts, ts, 42)

    # Full reload override
    p_full = build_composite_predicate(_make_wm(last_ts=ts, last_pk=42), ts_expr="t.ModifiedAtUtc", pk_expr="t.ID", full_reload=True)
    assert p_full.sql == "1 = 1"


def test_monotonic_pk_predicate_initial_and_incremental():
    p_init = build_monotonic_pk_predicate(
        _make_wm(schema="inventory", table="InventoryTransaction", strategy="MONOTONIC_PK", last_pk=None, lookback=0),
        pk_expr="it.InventoryTransactionID",
    )
    assert p_init.sql == "1 = 1" and p_init.params == ()

    p_inc = build_monotonic_pk_predicate(
        _make_wm(schema="inventory", table="InventoryTransaction", strategy="MONOTONIC_PK", last_pk=3559, lookback=0),
        pk_expr="it.InventoryTransactionID",
    )
    assert p_inc.sql == "(it.InventoryTransactionID > ?)"
    assert p_inc.params == (3559,)


def test_header_to_line_where_clause_propagation():
    dlv_spec = next(s for s in ALL_STAGING_TARGETS if s.name == "DeliveryLine")
    t_hdr = datetime(2026, 12, 31, 9, 0, 0)
    t_line = datetime(2026, 12, 31, 10, 0, 0)

    hdr_wm = _make_wm(watermark_id=13, schema="logistics", table="Delivery", last_ts=t_hdr, last_pk=500, lookback=0)
    line_wm = _make_wm(watermark_id=14, schema="logistics", table="DeliveryLine", last_ts=t_line, last_pk=2600, lookback=0)

    pred = _build_where_clause(dlv_spec, line_wm, hdr_wm, full_reload=False)
    assert " OR " in pred.sql
    assert "d.[ModifiedAtUtc]" in pred.sql
    assert "dl.[ModifiedAtUtc]" in pred.sql
    assert pred.params == (t_hdr, t_hdr, 500, t_line, t_line, 2600)


def test_merge_composite_and_monotonic_watermarks_never_regress():
    t1 = datetime(2026, 12, 31, 12, 0, 0)
    t0 = t1 - timedelta(seconds=120)
    t2 = t1 + timedelta(seconds=5)

    # Older overlap row does NOT regress prior watermark
    assert merge_composite_watermark(t1, 100, t0, 999) == (t1, 100)
    # Same timestamp with lower PK does NOT regress
    assert merge_composite_watermark(t1, 100, t1, 50) == (t1, 100)
    # Same timestamp with higher PK advances PK
    assert merge_composite_watermark(t1, 100, t1, 150) == (t1, 150)
    # Newer timestamp advances both
    assert merge_composite_watermark(t1, 100, t2, 10) == (t2, 10)
    # Empty observation preserves prior
    assert merge_composite_watermark(t1, 100, None, None) == (t1, 100)

    assert merge_monotonic_watermark(500, 400) == 500
    assert merge_monotonic_watermark(500, 600) == 600
    assert merge_monotonic_watermark(500, None) == 500
    assert merge_monotonic_watermark(None, 600) == 600


def test_prepare_staging_row_customer_split_hashes_and_inventory_no_hash():
    cust_spec = next(s for s in ALL_STAGING_TARGETS if s.name == "Customer")
    raw_cust = (1, "CUST-001", "Acme Foods", "a@acme.lk", "011-123", "Hotel", "Colombo", "Western", "DC-01", "Colombo DC", True, datetime(2026, 1, 1))
    row_a = _prepare_staging_row(cust_spec, raw_cust, batch_id=10, source_database="DE_FOOD_SOURCE_DEV")
    assert len(row_a) == len(cust_spec.insert_columns)
    assert len(row_a[-2]) == 32 and len(row_a[-1]) == 32  # RowHashScd1, RowHashScd2

    # Changing Email (SCD1) changes RowHashScd1 only, NOT RowHashScd2
    raw_cust_scd1 = (1, "CUST-001", "Acme Foods", "new@acme.lk", "011-123", "Hotel", "Colombo", "Western", "DC-01", "Colombo DC", True, datetime(2026, 1, 1))
    row_b = _prepare_staging_row(cust_spec, raw_cust_scd1, batch_id=10, source_database="DE_FOOD_SOURCE_DEV")
    assert row_a[-2] != row_b[-2]
    assert row_a[-1] == row_b[-1]

    # InventoryTransaction has no RowHash column
    inv_spec = next(s for s in ALL_STAGING_TARGETS if s.name == "InventoryTransaction")
    raw_inv = tuple(range(len(inv_spec.staging_data_columns) + 1))  # includes 1 trailing WM col
    staged_inv = _prepare_staging_row(inv_spec, raw_inv, batch_id=10, source_database="DE_FOOD_SOURCE_DEV")
    assert len(staged_inv) == len(inv_spec.insert_columns)
