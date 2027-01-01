# ADR-010: Watermark Management & Atomic Control Finalisation

- **Status:** Accepted & Implemented (`batch.py`, `001a_control_fix_advance_watermark.sql`)
- **Date:** 2027-01-01
- **Context:** Advancing watermarks independently risks leaving a batch `Succeeded` with partially advanced watermarks, or advancing a watermark past a failed/unreconciled batch.

## Decision
1. All **14 active watermarks** (`FULL_HASH`, `COMPOSITE_TS_PK` with `300s` lookback, `MONOTONIC_PK`) are enforced by `ctl.usp_AdvanceWatermark` (including composite timestamp+PK tie-break fix and non-regression guard Msg 53007).
2. `BatchLifecycleManager.finalise_batch_atomically()` marks `BatchRun = Succeeded` and advances all 14 watermarks inside **one atomic `DE_FOOD_CONTROL` transaction**, draining all pyodbc result sets before commit.
3. On ambiguous commit acknowledgement loss, `_reconcile_ambiguous_commit()` performs bounded read-only reconnect probes rather than blindly retrying `commit()` or replaying watermark advancement.
4. Failed batches never auto-advance watermarks; retries always open a **new `BatchID`** (`RetryOfBatchID`).
5. A crash between `dw_pub_conn.commit()` and control finalisation produces the documented recoverable state **"DW published, control finalisation pending"**, resolved manually via `--abandon-stale` (never auto-abandoned by scheduler).
