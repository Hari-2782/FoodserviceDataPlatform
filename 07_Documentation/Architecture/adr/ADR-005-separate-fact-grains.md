# ADR-005: Separate Fact Grains (No Mixed-Grain Fact Tables)

- **Status:** Accepted (Phase 4.2A) — *Implementation pending Phase 4.2B*
- **Date:** 2026-12-30
- **Baseline:** `main` at `dfb3ead66fd421db1351b3cf7c57347bed03fd70`

## Context
Foodservice operations have multiple 1-to-many transactional chains:
- One `PurchaseOrderLine` may have **multiple partial `PurchaseReceiptLine`s**.
- One `SalesOrderLine` may have **multiple partial `DeliveryLine`s** (and potentially a different fulfilling `DistributionCentreID`).
- `InventoryTransaction` records **additive movement deltas** while `InventoryBalance` records **semi-additive point-in-time stock balances**.

Combining different grains into a single wide fact table causes double-counting (fan-out) of monetary/quantity measures and forces misleading `NULL` placeholders.

## Decision
Enforce **one explicit, atomic business grain per fact table**:
1. `dw.FactSales` — 1 row per `sales.SalesOrderLine`.
2. `dw.FactPurchase` — 1 row per `procurement.PurchaseOrderLine`.
3. `dw.FactPurchaseReceipt` — 1 row per `procurement.PurchaseReceiptLine` *(separate from `FactPurchase`)*.
4. `dw.FactInventoryTransaction` — 1 row per `inventory.InventoryTransaction`.
5. `dw.FactInventoryDailySnapshot` — 1 row per `SnapshotDateKey × InventoryLotID` *(architecturally approved, **deferred** from Phase 4.2B physical implementation)*.
6. `dw.FactDelivery` — 1 row per `logistics.DeliveryLine` *(separate from `FactSales`, linked via degenerate `OrderNumber`/`SalesOrderLineID` lineage keys only)*.

## Trade-Offs & Consequences
- **Pros:** Guarantees mathematically accurate `SUM`/KPI aggregations without fan-out; cleanly captures partial receipts, partial deliveries, cross-DC fulfilment, and additive vs semi-additive measure semantics; supports clean Power BI star schemas using conformed dimensions.
- **Cons:** Cross-stage funnel queries (e.g., ordered vs delivered vs invoiced) require aggregating each fact to shared grain (`SalesOrderLineID` or `OrderDate × Product × DC`) before joining inside `mart.*` views or DAX measures.
