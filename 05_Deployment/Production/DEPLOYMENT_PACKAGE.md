# Production Deployment Package — `DE_FOOD_DW` & `DE_FOOD_CONTROL`

> **STATUS: PREPARED FOR REVIEW — NOT EXECUTED.** Requires explicit `APPROVE PRODUCTION` and separate per-operation DBA/owner sign-off for each script and SHA-256 below.

- **Target Instance:** `localhost\DEPROJECT_RE` (Windows Authentication only)
- **Backup Location:** `C:\SQL_NATIVE_BACKUPS` (never `D:` or removable `E:`)
- **Pending Production Schema Delta:** `DE_FOOD_DW.dw.FactDelivery.ShortQuantity` is currently `DECIMAL(18,3) NOT NULL` (`is_nullable = 0`), while `DE_FOOD_DW_TEST` is `DECIMAL(18,3) NULL` (`is_nullable = 1`). Migration `001` below is **mandatory** before any production ETL load.

---

## 1. Exact Script Inventory & SHA-256 Manifest

| Order | Target DB | Script | SHA-256 | Current Production State |
|---:|---|---|---|---|
| Ref | `DE_FOOD_DW` | `01_Database\Warehouse\Migrations\000_warehouse_foundation_deploy.sql` | `D49B35BED9F43FF951F7CD15D2BCAD88B1F35B05A1CE29E55A23868D316EECD3` | Already deployed |
| **1** | **`DE_FOOD_DW`** | **`01_Database\Warehouse\Migrations\001_warehouse_factdelivery_shortqty_nullable.sql`** | **`1F08B8E936FF7B738ABBC290C6FCE713AADDEF28F2178B73D6D7C8ADF8C82512`** | **PENDING — must execute** |
| Verify | `DE_FOOD_DW` | `01_Database\Warehouse\Migrations\verify_warehouse_schema.sql` | `0BDBC8289BB5532304572E0CD6CE9B1C4C110364405528AABBE09C50FAC9C769` | Post-migration verify (auto-called by `001`) |
| Ref | `DE_FOOD_CONTROL` | `01_Database\Control\Migrations\000_control_foundation_deploy.sql` | `A4C1B1548EB3B40114CE18980732E45F756795AB42CB25A0A9514FD951C22979` | Already deployed |
| Ref | `DE_FOOD_CONTROL` | `01_Database\Control\Migrations\001a_control_fix_advance_watermark.sql` | `A9DFD7C5DDECF5DF44B605D78166C844E57FA8B5A4132DD97A4507D134041F70` | Already deployed |
| Ref | `DE_FOOD_CONTROL` | `01_Database\Control\Migrations\001_control_seed_etl_metadata.sql` | `CDEDC9714BF70B4D2ED1AE9DDE7D3FD38CEE5C2B995B203AC5AC68506386C3A0` | Already deployed (`1` pipeline, `14` watermarks) |
| Verify | `DE_FOOD_CONTROL` | `01_Database\Control\Migrations\verify_control_schema.sql` | `59CEF8BDA2FDA910334ABB83BEC9836895CBBA4CA4C9AAA8041BF9C5C83DCA80` | Re-verify before Gate 5 |
| Ref | `DE_FOOD_SOURCE_DEV` | `01_Database\Security\01_source_dev_etl_reader_role.sql` | `B559673D5B789F7682B914D78F41B2E7730E19B29F0D80168BC6A6E078AB4DF0` | Already deployed (role only, no SQL login) |
| Ref | `DE_FOOD_DW` | `01_Database\Security\02_dw_etl_writer_role.sql` | `3C71827037AFA68C6D1C705538B6D12398BEC3EB85E9A656AF6F28A0F7A6F10E` | Already deployed (role only, no SQL login) |
| Ref | `DE_FOOD_CONTROL` | `01_Database\Security\03_control_etl_writer_role.sql` | `231BE66B463FF01754E86E720FD28AEDD647DC8925C75D0C40615E4BE416DCEA` | Already deployed (role only, no SQL login) |

*(Full machine-readable manifest: [MANIFEST.sha256](MANIFEST.sha256).)*

---

## 2. Preconditions (Before Executing Migration `001` on `DE_FOOD_DW`)

1. Fresh non-copy-only `FULL WITH CHECKSUM` backups on `C:\SQL_NATIVE_BACKUPS` of `DE_FOOD_DW`, `DE_FOOD_CONTROL`, and `DE_FOOD_SOURCE_DEV`, plus `RESTORE VERIFYONLY` and scratch restore `DBCC CHECKDB = 0 errors`.
2. Owner decisions closed in [PHASE_12_DECISION_REGISTER.md](../../07_Documentation/Architecture/PHASE_12_DECISION_REGISTER.md) (`D-01` through `D-09`).
3. Verify SHA-256 of `001_warehouse_factdelivery_shortqty_nullable.sql` matches `1F08B8E936FF7B738ABBC290C6FCE713AADDEF28F2178B73D6D7C8ADF8C82512`.
4. Confirm `DE_FOOD_DW` is `ONLINE`, `FULL` recovery, and no active ETL processes hold locks.

## 3. Authorized Production Commands (DO NOT RUN WITHOUT APPROVAL)

```powershell
# Migration 001 on DE_FOOD_DW (metadata-only widening, ~<1s downtime)
sqlcmd -S "localhost\DEPROJECT_RE" -E -C -d "DE_FOOD_DW" -b -W -I `
  -v ExpectedDatabase="DE_FOOD_DW" WarehouseRoot="01_Database\Warehouse" `
  -i "01_Database\Warehouse\Migrations\001_warehouse_factdelivery_shortqty_nullable.sql"

# Read-only dry run before initial load
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env dev --dry-run

# Controlled initial load (explicit owner go/no-go required)
.\.venv\Scripts\python.exe 02_ETL\Python\scripts\run_etl.py --env dev --allow-production-writes
```

## 4. Rollback Procedure
- **Migration `001` rollback:** Preferred — restore `DE_FOOD_DW` from the pre-migration `FULL WITH CHECKSUM` backup on `C:\SQL_NATIVE_BACKUPS`. Forward rollback (only if zero `NULL` `ShortQuantity` rows exist): `ALTER TABLE [dw].[FactDelivery] ALTER COLUMN [ShortQuantity] DECIMAL(18,3) NOT NULL;`.
- **Rejected initial load:** Restore `DE_FOOD_DW` **and** `DE_FOOD_CONTROL` **together** so warehouse state and watermarks remain mutually consistent.
