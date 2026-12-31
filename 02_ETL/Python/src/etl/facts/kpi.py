"""Pure business-rule helpers for FactDelivery 5-rule KPI precedence and tax allocation."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal, ROUND_HALF_UP

_SL_OFFSET = timezone(timedelta(hours=5, minutes=30))
_NON_FINAL_STATUSES = frozenset({"Planned", "Picking", "Dispatched", "InTransit"})
_FINAL_STATUSES = frozenset({"Delivered", "PartiallyDelivered", "Failed", "Returned"})


@dataclass(frozen=True)
class DeliveryKpiResult:
    short_quantity: Decimal | None
    is_delivered_on_time: int | None
    is_in_full: int | None
    is_otif: int | None
    quarantine_reason: str | None = None


def to_sri_lanka_business_date(utc_dt: datetime) -> date:
    """Convert a UTC timestamp (naive or aware) to Asia/Colombo (UTC+05:30) business date."""
    aware_utc = utc_dt.replace(tzinfo=timezone.utc) if utc_dt.tzinfo is None else utc_dt.astimezone(timezone.utc)
    return aware_utc.astimezone(_SL_OFFSET).date()


def compute_delivery_kpis(
    *,
    delivery_status: str,
    is_delivery_deleted: bool,
    is_line_deleted: bool,
    planned_delivery_date: date,
    delivered_at_utc: datetime | None,
    dispatched_qty: Decimal,
    delivered_qty: Decimal,
    returned_qty: Decimal,
) -> DeliveryKpiResult:
    """Evaluate ShortQuantity and the 5-rule ordered KPI precedence from ETL_DESIGN.md Section 7."""
    # Quarantine rule: Failed/Returned without DeliveredAtUtc must have DeliveredQuantity == 0
    if (
        delivery_status in ("Failed", "Returned")
        and delivered_at_utc is None
        and delivered_qty != Decimal("0")
    ):
        return DeliveryKpiResult(
            short_quantity=None,
            is_delivered_on_time=None,
            is_in_full=None,
            is_otif=None,
            quarantine_reason=(
                f"{delivery_status} delivery line with DeliveredAtUtc IS NULL has "
                f"non-zero DeliveredQuantity={delivered_qty}."
            ),
        )

    # ShortQuantity semantics
    if delivery_status in _NON_FINAL_STATUSES:
        short_qty: Decimal | None = None
    elif delivery_status == "Cancelled":
        short_qty = Decimal("0.000")
    else:
        short_qty = (dispatched_qty - delivered_qty - returned_qty).quantize(Decimal("0.001"))

    # Rule 1 — Deleted or Cancelled (takes priority even if DeliveredAtUtc is populated)
    if is_delivery_deleted or is_line_deleted or delivery_status == "Cancelled":
        return DeliveryKpiResult(
            short_quantity=short_qty,
            is_delivered_on_time=None,
            is_in_full=None,
            is_otif=None,
        )

    # Rule 2 — Failed or Returned without DeliveredAtUtc
    if delivery_status in ("Failed", "Returned") and delivered_at_utc is None:
        return DeliveryKpiResult(
            short_quantity=short_qty,
            is_delivered_on_time=None,
            is_in_full=0,
            is_otif=0,
        )

    line_in_full = (
        dispatched_qty > Decimal("0")
        and delivered_qty == dispatched_qty
        and returned_qty == Decimal("0")
    )

    # Rule 3 — PartiallyDelivered without DeliveredAtUtc
    if delivery_status == "PartiallyDelivered" and delivered_at_utc is None:
        return DeliveryKpiResult(
            short_quantity=short_qty,
            is_delivered_on_time=None,
            is_in_full=1 if line_in_full else 0,
            is_otif=None if line_in_full else 0,
        )

    # Rule 4 — Non-final statuses without DeliveredAtUtc
    if delivery_status in _NON_FINAL_STATUSES and delivered_at_utc is None:
        return DeliveryKpiResult(
            short_quantity=short_qty,
            is_delivered_on_time=None,
            is_in_full=None,
            is_otif=None,
        )

    # Rule 5 — Completed Delivered with DeliveredAtUtc populated
    if delivery_status == "Delivered" and delivered_at_utc is not None:
        on_time = 1 if to_sri_lanka_business_date(delivered_at_utc) <= planned_delivery_date else 0
        in_full = 1 if line_in_full else 0
        otif = 1 if (on_time == 1 and in_full == 1) else 0
        return DeliveryKpiResult(
            short_quantity=short_qty,
            is_delivered_on_time=on_time,
            is_in_full=in_full,
            is_otif=otif,
        )

    # Defensive fallback for any other status without DeliveredAtUtc
    return DeliveryKpiResult(
        short_quantity=short_qty,
        is_delivered_on_time=None,
        is_in_full=None,
        is_otif=None,
    )


def allocate_header_tax(
    header_tax: Decimal,
    line_net_totals: list[Decimal],
) -> list[Decimal]:
    """Allocate header tax proportionally across lines with residual adjustment on the last line."""
    if not line_net_totals:
        return []
    total_net = sum(line_net_totals, Decimal("0.0000"))
    if total_net == Decimal("0") or header_tax == Decimal("0"):
        return [Decimal("0.0000") for _ in line_net_totals]

    allocated: list[Decimal] = []
    running = Decimal("0.0000")
    for idx, net in enumerate(line_net_totals):
        if idx == len(line_net_totals) - 1:
            share = (header_tax - running).quantize(Decimal("0.0001"), rounding=ROUND_HALF_UP)
        else:
            share = ((header_tax * net) / total_net).quantize(Decimal("0.0001"), rounding=ROUND_HALF_UP)
            running += share
        allocated.append(share)
    return allocated
