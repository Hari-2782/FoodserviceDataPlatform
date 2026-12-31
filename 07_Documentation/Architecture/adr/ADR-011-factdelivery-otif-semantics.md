# ADR-011: FactDelivery OTIF Semantics & Timezone Cutover

- **Status:** Accepted & Implemented (`facts/kpi.py`, migration `001` on `TEST` only)
- **Date:** 2027-01-01
- **Context:** `logistics.usp_ConfirmDelivery` intentionally populates `DeliveredAtUtc` only for `Delivered`, leaving it `NULL` for `PartiallyDelivered`, `Failed`, and `Returned`. `PlannedDeliveryDate` is a Sri Lanka (`Asia/Colombo`, UTC+05:30) business-calendar date.

## Decision
1. **`ShortQuantity`** is nullable (`DECIMAL(18,3) NULL`): `NULL` for non-final statuses (`Planned`, `Picking`, `Dispatched`, `InTransit`), `0` for `Cancelled`, and `DispatchedQuantity - DeliveredQuantity - ReturnedQuantity` for final statuses. *(Deployed on `DE_FOOD_DW_TEST`; pending approved migration `001` on `DE_FOOD_DW`.)*
2. **Ordered KPI precedence:**
   - Rule 1: Deleted or `Cancelled` → all 3 KPIs `NULL`.
   - Rule 2: `Failed` / `Returned` with `DeliveredAtUtc IS NULL` → `OnTime=NULL, InFull=0, OTIF=0` (quarantine if `DeliveredQuantity <> 0`).
   - Rule 3: `PartiallyDelivered` with `DeliveredAtUtc IS NULL` → `OnTime=NULL`; `InFull=1` iff full & 0 returned; `OTIF=0` if short, else `NULL` (unknown timeliness).
   - Rule 4: Non-final statuses → all 3 KPIs `NULL`.
   - Rule 5: `Delivered` with valid `DeliveredAtUtc` → convert UTC to `'Sri Lanka Standard Time'` before comparing against `PlannedDeliveryDate`.
3. **Reporting:** Expose **Known-outcome OTIF rate**, **`UnknownOTIFLineCount`**, and **`UnknownOTIFPct`** side by side (`~17.24%` unknown on `DE_FOOD_SOURCE_DEV` active lines). Never classify `NULL` OTIF as pass or fail.
