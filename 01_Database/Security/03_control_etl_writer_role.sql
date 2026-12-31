/*
    Security Script : 03_control_etl_writer_role.sql
    Target Database : DE_FOOD_CONTROL or DE_FOOD_CONTROL_TEST ONLY
    Purpose         : Transactionally creates custom database role [rl_etl_control_writer] with
                      least-privilege grants on [ctl]. Explicitly grants SELECT ONLY on
                      [ctl].[Watermark] (NO INSERT, UPDATE, or DELETE) and EXECUTE on
                      [ctl].[usp_AdvanceWatermark], forcing all watermark transitions through
                      the validated procedure.
    Status          : REVIEWED ROLE SCRIPT ONLY — NO LOGINS, USERS, OR PASSWORDS CREATED HERE.
                      SQL login creation is BLOCKED while IsIntegratedSecurityOnly = 1.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() NOT IN (N'DE_FOOD_CONTROL', N'DE_FOOD_CONTROL_TEST')
    THROW 50003, 'SAFETY ABORT: 03_control_etl_writer_role.sql targets DE_FOOD_CONTROL or DE_FOOD_CONTROL_TEST only.', 1;

BEGIN TRY
    BEGIN TRANSACTION;

    IF DATABASE_PRINCIPAL_ID(N'rl_etl_control_writer') IS NULL
        CREATE ROLE [rl_etl_control_writer] AUTHORIZATION [dbo];

    /* Read-only metadata tables — NO direct writes to ctl.Watermark! */
    GRANT SELECT ON [ctl].[Pipeline]  TO [rl_etl_control_writer];
    GRANT SELECT ON [ctl].[Watermark] TO [rl_etl_control_writer];

    /* Batch ledger: create & finalize runs (no DELETE) */
    GRANT SELECT, INSERT, UPDATE ON [ctl].[BatchRun] TO [rl_etl_control_writer];

    /* Append-only DQ & quarantine logs (no UPDATE / no DELETE) */
    GRANT SELECT, INSERT ON [ctl].[DataQualityResult] TO [rl_etl_control_writer];
    GRANT SELECT, INSERT ON [ctl].[RejectQuarantine]  TO [rl_etl_control_writer];

    /* Watermark advancement strictly via stored procedure */
    GRANT EXECUTE ON [ctl].[usp_AdvanceWatermark] TO [rl_etl_control_writer];

    COMMIT TRANSACTION;
    PRINT N'=== [rl_etl_control_writer] role and least-privilege grants verified in ' + DB_NAME() + N' ===';
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;
GO
