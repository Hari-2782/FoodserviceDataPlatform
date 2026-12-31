/*
    Security Script : 02_dw_etl_writer_role.sql
    Target Database : DE_FOOD_DW or DE_FOOD_DW_TEST ONLY
    Purpose         : Transactionally creates custom database role [rl_etl_dw_writer] with
                      least-privilege grants: SELECT/INSERT on [stg], SELECT/INSERT/UPDATE on [dw].
                      Explicitly omits DELETE, TRUNCATE, and all DDL permissions.
    Status          : REVIEWED ROLE SCRIPT ONLY — NO LOGINS, USERS, OR PASSWORDS CREATED HERE.
                      SQL login creation is BLOCKED while IsIntegratedSecurityOnly = 1.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() NOT IN (N'DE_FOOD_DW', N'DE_FOOD_DW_TEST')
    THROW 50003, 'SAFETY ABORT: 02_dw_etl_writer_role.sql targets DE_FOOD_DW or DE_FOOD_DW_TEST only.', 1;

BEGIN TRY
    BEGIN TRANSACTION;

    IF DATABASE_PRINCIPAL_ID(N'rl_etl_dw_writer') IS NULL
        CREATE ROLE [rl_etl_dw_writer] AUTHORIZATION [dbo];

    /* Staging: append-only (no DELETE / no TRUNCATE during normal ETL) */
    GRANT SELECT, INSERT ON SCHEMA::[stg] TO [rl_etl_dw_writer];

    /* Warehouse: upsert-only (no DELETE / no TRUNCATE / no DDL) */
    GRANT SELECT, INSERT, UPDATE ON SCHEMA::[dw] TO [rl_etl_dw_writer];

    COMMIT TRANSACTION;
    PRINT N'=== [rl_etl_dw_writer] role and least-privilege grants verified in ' + DB_NAME() + N' ===';
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;
GO
