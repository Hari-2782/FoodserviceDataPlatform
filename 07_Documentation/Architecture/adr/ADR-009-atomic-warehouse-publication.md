# ADR-009: Atomic Warehouse Publication

- **Status:** Accepted & Implemented (`runner.py`, commit `26cff95`)
- **Date:** 2027-01-01
- **Context:** Earlier designs committed each dimension and fact chunk in separate transactions. A reconciliation failure could leave partially updated warehouse facts visible to BI readers even though watermarks were held.

## Decision
Execute all dimension loads, all five fact loads, and all 19 source-to-DW reconciliation checks inside **one shared `dw_pub_conn` transaction** (`autocommit=False`, `commit=False` on all inner loaders, zero T-SQL `BEGIN/COMMIT/ROLLBACK TRANSACTION`).
- `dw_pub_conn.commit()` executes **only after** all 19 reconciliation checks pass.
- Any dimension, fact, or reconciliation exception rolls back `dw_pub_conn` completely so zero partial changes become visible.
- Staging (`stg.*`) and control diagnostics (`ctl.BatchRun`, `ctl.DataQualityResult`, `ctl.RejectQuarantine`) stay outside `dw_pub_conn` so failed batches retain forensic evidence.

## Trade-Offs & Evidence
- **Pros:** BI readers never see partial/unreconciled batches; verified against injected dim/fact/recon failures and real `os._exit(137)` kill recovery.
- **Cons:** Under `RCSI=0` on `DE_FOOD_DW`, readers block during publication (`1.51s` at 1x, `6.01s` at 10x for `DimProduct`). Enabling `READ_COMMITTED_SNAPSHOT ON` on `DE_FOOD_DW` is a separate optional decision if daytime BI queries run concurrently.
