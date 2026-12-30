# ADR-002: Hybrid Incremental Extraction Strategy (No Change Tracking Yet)

- **Status:** Accepted (Phase 4.2A) — *Implementation pending Phase 4.3*
- **Date:** 2026-12-30
- **Baseline:** `main` at `dfb3ead66fd421db1351b3cf7c57347bed03fd70`

## Context
Live metadata inspection of `DE_FOOD_SOURCE_DEV` revealed three distinct audit profiles across the 22 source tables:
1. All 5 `core.*` tables lack `ModifiedAtUtc`, `RowVer`, and `IsDeleted` (`ProductCategory` has no timestamp at all).
2. All 8 mutable transactional tables (`SalesOrder*`, `PurchaseOrder*`, `PurchaseReceipt*`, `Delivery*`) have `ModifiedAtUtc`, `RowVer`, `IsDeleted`, and existing `IX_*_ModifiedAtUtc (ModifiedAtUtc, <PK>)` indexes.
3. Immutable append-only tables (`InventoryTransaction`, `DeliveryEvent`) have monotonic `BIGINT IDENTITY` PKs (`InventoryTransactionID`, `DeliveryEventID`).
4. SQL Server Change Tracking is `OFF` (`0`) across all 5 databases.

## Decision
Use a **hybrid incremental extraction strategy** tailored per table group:
- **`FULL_HASH`** (full extract + SHA-256 `RowHash` diff): `core.*`, `logistics.Carrier`, `logistics.Vehicle`. Missing `core.*` keys are **quarantined** (`CORE_DISAPPEARANCE`), never auto-deleted.
- **`COMPOSITE_TS_PK`** (`(ModifiedAtUtc, <PK>)` + `300s` lookback overlap): all 8 mutable transactional tables, leveraging existing `IX_*_ModifiedAtUtc` indexes, with header-to-line unioning when a parent header changes.
- **`MONOTONIC_PK`** (`PK > @LastPK`): append-only `inventory.InventoryTransaction` and `logistics.DeliveryEvent`.
- **Load pattern:** Prefer explicit staged **`UPDATE` + `INSERT`** transactions over unprotected SQL Server `MERGE`.

## Alternatives Considered
- **Enable SQL Server Change Tracking:** Deferred — adds OLTP write overhead, retention cleanup jobs, and schema changes while `core.*` remains manageable with hash diffs even at target scale (`100K` customers, `25K` products).
- **Full reload everywhere:** Rejected for large target transactional volumes (`5M` sales lines, `3M` inventory txns).
- **Unprotected `MERGE`:** Rejected due to known SQL Server concurrency/Halloween edge cases and harder debugging compared to explicit `UPDATE` + `INSERT`.

## Trade-Offs & Consequences
- **Pros:** Zero source schema modifications; reuses existing `IX_*_ModifiedAtUtc` indexes; detects updates on `core.*` despite missing `ModifiedAtUtc`; handles same-millisecond ties and in-flight commits via lookback overlap + idempotent upserts.
- **Cons:** Relies on operational SPs maintaining `ModifiedAtUtc` (mitigated via periodic full reconciliation); `FULL_HASH` scans small master tables every run; `READ COMMITTED` extracts require reconciliation to catch concurrent mid-extract changes (defer `RCSI`/`SNAPSHOT` until concurrent OLTP writers exist).
