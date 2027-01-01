# ADR-008: Physical Source Hard-Delete Policy

- **Status:** Policy Gate Open — **Pending Owner Decision**
- **Date:** 2027-01-01
- **Context:** All five fact loaders use upsert-only (`UPDATE` + `INSERT`) logic and never delete rows from `dw.Fact*`. Core dimension disappearance (`> 5%`) triggers a critical DQ block without deleting `dw.Dim*` rows.

## Empirical Finding (Phase 11)
- **Soft delete (`IsDeleted = 1`):** Propagated cleanly on both incremental and `--full-reload` runs (`dw.FactSales.IsOrderDeleted` / `IsLineDeleted = 1`), provided parent header totals remain reconciled.
- **Physical hard delete (`DELETE`) of a loaded fact row:** Leaves an orphan in `dw.Fact*` that fails reconciliation on **both** incremental (`BatchID=534`) and `--full-reload` (`BatchID=535`, `exp=2607, act=2608`), blocking publication until an approved delete-handling mechanism is implemented.
- **Physical hard delete of core dimension row (`logistics.Carrier`):** Triggers `DQ_CORE_DISAPPEAR_*` (`> 5%` critical block) and preserves the `dw.Dim*` row.

## Policy Gate (Owner Decision Required)
1. **Option 1 — Soft-Delete-Only Contract:** Enforce `IsDeleted = 1` in source applications with formal risk acceptance that physical fact deletes block ETL publication and require escalation.
2. **Option 2 — Defer Cutover for Delete Capture:** Implement commit-ordered delete capture (e.g., SQL Server Change Tracking `SYS_CHANGE_OPERATION = 'D'`) in a future phase before production cutover.

## Operational Rule
Operators must **never** manually delete `dw.Fact*` rows or suppress reconciliation checks.
