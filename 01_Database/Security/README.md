# Least-Privilege ETL Security Scripts (`01_Database/Security/`)

- **Current Status:** **SQL Login Creation & Login Permission Tests BLOCKED** (`SERVERPROPERTY('IsIntegratedSecurityOnly') = 1` on `localhost\DEPROJECT_RE`; Windows Authentication only).
- **No passwords or credentials** are stored in any script, config file, or Git commit.
- **No server-level roles** (`sysadmin`), `db_owner`, or `db_ddladmin` are ever granted to ETL runtime identities.

## Custom Database Roles & Scopes

| Script | Allowed Database(s) | Custom Role | Exact Grants | Explicitly Omitted |
|---|---|---|---|---|
| `01_source_dev_etl_reader_role.sql` | `DE_FOOD_SOURCE_DEV` only | `rl_etl_source_reader` | `SELECT` on 17 approved source tables + 4 reconciliation views | Zero mapping in `DE_FOOD_SOURCE`; no `INSERT`/`UPDATE`/`DELETE`/`EXECUTE`/DDL |
| `02_dw_etl_writer_role.sql` | `DE_FOOD_DW`, `DE_FOOD_DW_TEST` | `rl_etl_dw_writer` | `SELECT, INSERT` on `stg`; `SELECT, INSERT, UPDATE` on `dw` | No `DELETE`, `TRUNCATE`, or DDL |
| `03_control_etl_writer_role.sql` | `DE_FOOD_CONTROL`, `DE_FOOD_CONTROL_TEST` | `rl_etl_control_writer` | `SELECT` on `ctl.Pipeline`, `ctl.Watermark`; `SELECT, INSERT, UPDATE` on `ctl.BatchRun`; `SELECT, INSERT` on `ctl.DataQualityResult`, `ctl.RejectQuarantine`; `EXECUTE` on `ctl.usp_AdvanceWatermark` | **No `INSERT`, `UPDATE`, or `DELETE` on `ctl.Watermark`**; no `DELETE` on any `ctl.*` table |

## Separate Production vs. Test Identities (Provisioned Only After Mixed Mode Approval)
- Production/Dev runtime: `etl_source_reader` (`DE_FOOD_SOURCE_DEV`), `etl_dw_writer` (`DE_FOOD_DW`), `etl_control_writer` (`DE_FOOD_CONTROL`).
- Test runtime: `etl_source_reader` (`DE_FOOD_SOURCE_DEV` read-only), `etl_dw_test_writer` (`DE_FOOD_DW_TEST`), `etl_control_test_writer` (`DE_FOOD_CONTROL_TEST`).
