# ADR-007: Late-Committing Source Changes Beyond Lookback Window

- **Status:** Accepted Interim Control — **Long-Term Option Pending Owner Decision**
- **Date:** 2027-01-01
- **Context:** `COMPOSITE_TS_PK` extraction uses `ModifiedAtUtc` with `LookbackSeconds = 300`. In-flight OLTP transactions that begin before the ETL watermark read and commit afterward with `ModifiedAtUtc` older than 300s (`-600s`) are missed by normal incremental extraction. Even `SNAPSHOT` isolation does **not** solve this.

## Observed Behavior (Phase 11)
- **Inside `300s` (`-60s`):** Recovered automatically by the next incremental run.
- **Beyond `300s` (`-600s`), affecting reconciled counts/totals (e.g., `INSERT`):** Reconciliation detects mismatch and blocks publication until `--full-reload` recovers it.
- **Beyond `300s` (`-600s`), non-reconciled column only (e.g., `SalesOrder.OrderStatus`):** Incremental runs **succeed silently** with `19/19` checks passing; drift persists until a successful `--full-reload`.

## Options Evaluated
1. **Interim (Implemented):** Pair `300s` lookback with a scheduled nightly `-FullReload` (`scheduled_etl_wrapper.ps1 -FullReload`), bounding drift to ~1 day if the reload succeeds (longer if it fails). Zero source DDL changes.
2. **Preferred Long-Term (Future Work):** SQL Server **Change Tracking (`CHANGETABLE`)** tracks commit-ordered versions, immune to wall-clock skew and long open transactions, with no SQL Server Agent requirement.
3. **Alternatives:** CDC (heavier; Agent + log coupling) or `rowversion` + `MIN_ACTIVE_ROWVERSION()` (requires source table DDL changes).

## Consequences
Nightly `--full-reload` is an operational **recovery/drift-closure** mechanism, **not** guaranteed real-time change capture. Failed nightly reloads must be treated as open data-correctness incidents.
