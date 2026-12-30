# ADR-003: Dimension Slowly Changing Dimension (SCD) Policy

- **Status:** Accepted (Phase 4.2A) — *Implementation pending Phase 4.2B*
- **Date:** 2026-12-30
- **Baseline:** `main` at `dfb3ead66fd421db1351b3cf7c57347bed03fd70`

## Context
Foodservice margin, category mix, and regional customer analytics require accurate historical context when product pricing, categories, suppliers, or customer segments change over time. Conversely, over-applying SCD Type 2 to tiny, stable operational tables adds join complexity and maintenance burden without analytical benefit.

## Decision
Apply targeted SCD types per dimension:
- **`dw.DimProduct` — SCD Type 2:** Track `ProductName`, flattened category hierarchy (`CategoryCode`, `CategoryName`, `ParentCategoryCode`, `ParentCategoryName`), `PrimarySupplierCode`/`Name`, `UnitOfMeasure`, `UnitCost`, `UnitPrice`, `IsPerishable`, `IsActive`.
- **`dw.DimCustomer` — Hybrid SCD Type 1 + Type 2:**
  - **Type 2 (`RowHashScd2`):** `CustomerType`, `City`, `Province`, `HomeCentreCode`, `HomeCentreName`, `IsActive`.
  - **Type 1 (`RowHashScd1`):** `CustomerName`, `Email`, `Phone` (updated in place across all versions for clean typo/contact corrections).
- **`dw.DimSupplier`, `dw.DimDistributionCentre`, `dw.DimCarrier` — SCD Type 1:** Maintain `RowHash` columns so Type 2 can be introduced later if business requirements evolve.
- **`dw.DimDate` — Static:** Pre-populated calendar (`2020-01-01`–`2030-12-31`) + sentinel keys `19000101`/`99991231`.
- **Historical lookup:** Facts resolve SCD2 surrogate keys using **business-event dates** (`OrderDate`, `ReceiptDate`, `OccurredAtUtc`, `COALESCE(DispatchedAtUtc, PlannedDeliveryDate)`) against `[EffectiveFromUtc, EffectiveToUtc)`. Baseline initial load sets `EffectiveFromUtc = '1900-01-01T00:00:00.000'`.
- **Missing / late-arriving members:** Insert inferred stubs (`IsInferred = 1`), log `LATE_ARRIVING` in `DE_FOOD_CONTROL.ctl.RejectQuarantine`, and hydrate in place later without altering surrogate keys.
- **Disappearing `core.*` keys:** Never auto-delete or deactivate; log `CORE_DISAPPEARANCE` in quarantine.

## Trade-Offs & Consequences
- **Pros:** Preserves accurate historical product/customer reporting while keeping `DimSupplier`, `DimDistributionCentre`, and `DimCarrier` lean; avoids losing facts to late-arriving keys or silent master deletions.
- **Cons:** SCD2 lookup queries are slightly more complex than `IsCurrent = 1` joins; initial baseline has no pre-DW history (documented limitation).
