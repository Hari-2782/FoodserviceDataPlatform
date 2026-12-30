# ADR-004: Clustered Rowstore First Before Columnstore or Partitioning

- **Status:** Accepted (Phase 4.2A) — *Implementation pending Phase 4.2B*
- **Date:** 2026-12-30
- **Baseline:** `main` at `dfb3ead66fd421db1351b3cf7c57347bed03fd70`

## Context
Current source volume in `DE_FOOD_SOURCE_DEV` is **16,677 rows** across 22 tables (largest fact candidate: `FactInventoryTransaction` at `3,568` rows; `FactSales` at `2,615` rows). SQL Server 2025 Developer runs on a **16 GB RAM** host with `max server memory (MB) = 5120` (**5 GB cap**). Long-term project targets reach ~11.8 million rows across domains.

## Decision
Use **clustered rowstore** PKs + targeted nonclustered FK/date covering indexes + unique natural-key constraints for all Phase 4 tables. **Do not** deploy Clustered Columnstore Indexes (CCI) or table partitioning in Phase 4.

### Measured Re-Evaluation Thresholds
- **Clustered Columnstore (CCI):** Evaluate only when an individual fact table exceeds **`500,000–1,000,000` rows** (SQL Server CCI rowgroups target `102,400–1,048,576` rows; smaller tables stay trapped in rowstore delta stores and degrade write/memory behavior).
- **Table Partitioning:** Evaluate only when an individual fact exceeds **`10,000,000–20,000,000` rows** or requires sliding-window archival.

## Trade-Offs & Consequences
- **Pros:** Fast, predictable staged `UPDATE` + `INSERT` idempotent loads; low memory-grant pressure under the 5 GB cap; simple unique natural-key enforcement; zero premature complexity.
- **Cons:** Analytical scan compression will be added in a later performance phase once benchmark volumes (`medium`/`large` profiles) justify CCI — keeping `mart.*` semantic views decoupled allows swapping physical storage later without breaking BI.
