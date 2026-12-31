"""Offline unit tests for Phase 8B.5 FactDelivery 5-rule KPI precedence, Sri Lanka TZ, and tax allocation."""

from __future__ import annotations

import sys
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.facts.kpi import allocate_header_tax, compute_delivery_kpis, to_sri_lanka_business_date


def test_fact_delivery_rule1_deleted_or_cancelled_overrides_delivered_at_utc():
    ts = datetime(2026, 12, 30, 10, 0, 0)
    # Deleted delivery even with DeliveredAtUtc populated -> all KPIs NULL
    r_del = compute_delivery_kpis(
        delivery_status="Delivered",
        is_delivery_deleted=True,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 31),
        delivered_at_utc=ts,
        dispatched_qty=Decimal("5.000"),
        delivered_qty=Decimal("5.000"),
        returned_qty=Decimal("0.000"),
    )
    assert (r_del.is_delivered_on_time, r_del.is_in_full, r_del.is_otif) == (None, None, None)

    # Cancelled delivery even with DeliveredAtUtc populated -> ShortQuantity = 0, all KPIs NULL
    r_can = compute_delivery_kpis(
        delivery_status="Cancelled",
        is_delivery_deleted=False,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 31),
        delivered_at_utc=ts,
        dispatched_qty=Decimal("0.000"),
        delivered_qty=Decimal("0.000"),
        returned_qty=Decimal("0.000"),
    )
    assert r_can.short_quantity == Decimal("0.000")
    assert (r_can.is_delivered_on_time, r_can.is_in_full, r_can.is_otif) == (None, None, None)


def test_fact_delivery_rule2_failed_returned_and_quarantine():
    r_fail = compute_delivery_kpis(
        delivery_status="Failed",
        is_delivery_deleted=False,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 31),
        delivered_at_utc=None,
        dispatched_qty=Decimal("6.000"),
        delivered_qty=Decimal("0.000"),
        returned_qty=Decimal("0.000"),
    )
    assert r_fail.quarantine_reason is None
    assert r_fail.short_quantity == Decimal("6.000")
    assert (r_fail.is_delivered_on_time, r_fail.is_in_full, r_fail.is_otif) == (None, 0, 0)

    r_ret = compute_delivery_kpis(
        delivery_status="Returned",
        is_delivery_deleted=False,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 31),
        delivered_at_utc=None,
        dispatched_qty=Decimal("6.000"),
        delivered_qty=Decimal("0.000"),
        returned_qty=Decimal("6.000"),
    )
    assert r_ret.quarantine_reason is None
    assert r_ret.short_quantity == Decimal("0.000")
    assert (r_ret.is_delivered_on_time, r_ret.is_in_full, r_ret.is_otif) == (None, 0, 0)

    # Invalid non-zero DeliveredQuantity on Failed without DeliveredAtUtc -> quarantine!
    r_bad = compute_delivery_kpis(
        delivery_status="Failed",
        is_delivery_deleted=False,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 31),
        delivered_at_utc=None,
        dispatched_qty=Decimal("6.000"),
        delivered_qty=Decimal("1.000"),
        returned_qty=Decimal("0.000"),
    )
    assert r_bad.quarantine_reason is not None


def test_fact_delivery_rule3_partially_delivered_in_full_vs_short():
    # In-full line on PartiallyDelivered -> IsInFull=1, IsOTIF=NULL (unknown timeliness)
    r_full = compute_delivery_kpis(
        delivery_status="PartiallyDelivered",
        is_delivery_deleted=False,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 31),
        delivered_at_utc=None,
        dispatched_qty=Decimal("4.000"),
        delivered_qty=Decimal("4.000"),
        returned_qty=Decimal("0.000"),
    )
    assert r_full.short_quantity == Decimal("0.000")
    assert (r_full.is_delivered_on_time, r_full.is_in_full, r_full.is_otif) == (None, 1, None)

    # Short line on PartiallyDelivered -> IsInFull=0, IsOTIF=0 (definite OTIF failure)
    r_short = compute_delivery_kpis(
        delivery_status="PartiallyDelivered",
        is_delivery_deleted=False,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 31),
        delivered_at_utc=None,
        dispatched_qty=Decimal("4.000"),
        delivered_qty=Decimal("3.000"),
        returned_qty=Decimal("0.000"),
    )
    assert r_short.short_quantity == Decimal("1.000")
    assert (r_short.is_delivered_on_time, r_short.is_in_full, r_short.is_otif) == (None, 0, 0)


@pytest.mark.parametrize("status", ["Planned", "Picking", "Dispatched", "InTransit"])
def test_fact_delivery_rule4_non_final_statuses_have_null_short_qty_and_kpis(status: str):
    r = compute_delivery_kpis(
        delivery_status=status,
        is_delivery_deleted=False,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 31),
        delivered_at_utc=None,
        dispatched_qty=Decimal("5.000"),
        delivered_qty=Decimal("0.000"),
        returned_qty=Decimal("0.000"),
    )
    assert r.short_quantity is None
    assert (r.is_delivered_on_time, r.is_in_full, r.is_otif) == (None, None, None)


def test_fact_delivery_rule5_sri_lanka_timezone_cutover():
    # 18:29 UTC on Dec 30 = 23:59 Asia/Colombo on Dec 30 -> ON TIME vs Dec 30
    assert to_sri_lanka_business_date(datetime(2026, 12, 30, 18, 29, 0)) == date(2026, 12, 30)
    r_on_time = compute_delivery_kpis(
        delivery_status="Delivered",
        is_delivery_deleted=False,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 30),
        delivered_at_utc=datetime(2026, 12, 30, 18, 29, 0),
        dispatched_qty=Decimal("5.000"),
        delivered_qty=Decimal("5.000"),
        returned_qty=Decimal("0.000"),
    )
    assert (r_on_time.is_delivered_on_time, r_on_time.is_in_full, r_on_time.is_otif) == (1, 1, 1)

    # 18:45 UTC on Dec 30 = 00:15 Asia/Colombo on Dec 31 -> LATE vs Dec 30!
    assert to_sri_lanka_business_date(datetime(2026, 12, 30, 18, 45, 0)) == date(2026, 12, 31)
    r_late = compute_delivery_kpis(
        delivery_status="Delivered",
        is_delivery_deleted=False,
        is_line_deleted=False,
        planned_delivery_date=date(2026, 12, 30),
        delivered_at_utc=datetime(2026, 12, 30, 18, 45, 0),
        dispatched_qty=Decimal("5.000"),
        delivered_qty=Decimal("5.000"),
        returned_qty=Decimal("0.000"),
    )
    assert (r_late.is_delivered_on_time, r_late.is_in_full, r_late.is_otif) == (0, 1, 0)


def test_allocate_header_tax_exact_penny_reconciliation():
    shares = allocate_header_tax(Decimal("10.0000"), [Decimal("100.0000"), Decimal("100.0000"), Decimal("100.0000")])
    assert len(shares) == 3
    assert sum(shares, Decimal("0.0000")) == Decimal("10.0000")
    assert shares == [Decimal("3.3333"), Decimal("3.3333"), Decimal("3.3334")]
