# ADR-001: Separate Warehouse (`DE_FOOD_DW`) and Control (`DE_FOOD_CONTROL`) Databases

- **Status:** Accepted (Phase 4.2A) — *Implementation pending Phase 4.2B*
- **Date:** 2026-12-30
- **Baseline:** `main` at `dfb3ead66fd421db1351b3cf7c57347bed03fd70`

## Context
The repository already provisioned three distinct databases on `localhost\DEPROJECT`: operational source (`DE_FOOD_SOURCE` / `DE_FOOD_SOURCE_DEV`), analytical warehouse (`DE_FOOD_DW`), and ETL control (`DE_FOOD_CONTROL`). Both `DE_FOOD_DW` and `DE_FOOD_CONTROL` are currently empty (`ONLINE`, compat `170`).

## Decision
Keep strict three-database separation:
- `DE_FOOD_SOURCE_DEV` (`core`, `procurement`, `inventory`, `sales`, `logistics`, `staging`): **read-only** source for Phase 4 ETL (`DE_FOOD_SOURCE` remains untouched).
- `DE_FOOD_CONTROL` (`ctl`): persistent ETL metadata — `Pipeline`, `BatchRun`, `Watermark`, `DataQualityResult`, `RejectQuarantine`.
- `DE_FOOD_DW` (`stg`, `dw`, `mart`): landing staging, conformed star schema, and BI-facing views.

## Trade-Offs & Consequences
- **Pros:** Control history and quarantined records survive full DW reloads or rebuilds; clean backup/recovery separation; least-privilege roles map naturally per database; mirrors enterprise data platform isolation.
- **Cons:** Cross-database queries require three-part names (`DE_FOOD_CONTROL.ctl.*`) and cross-database transactions are avoided in favor of explicit Python-coordinated commits (audit records commit independently so failures remain visible).
- **Resource impact:** Minimal on SQL Server's `5120 MB` memory cap (`DE_FOOD_CONTROL` is pre-sized `128 MB` data / `64 MB` log).
