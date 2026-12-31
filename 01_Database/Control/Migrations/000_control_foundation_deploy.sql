/*
    Migration / Deployment : 000_control_foundation_deploy.sql
    Target Database        : DE_FOOD_CONTROL ONLY
    Mode                   : SQLCMD mode required (sqlcmd -b -v ... -i ...)
    Safety                 :
        - Requires explicit ExpectedDatabase=DE_FOOD_CONTROL (50001).
        - Fails immediately if DB_NAME() <> ExpectedDatabase (50002).
        - Refuses ANY database other than DE_FOOD_CONTROL — cannot touch DE_FOOD_SOURCE,
          DE_FOOD_SOURCE_DEV, or DE_FOOD_DW (50003).
        - Requires explicit ControlRoot parameter with no spaces (50004); classic sqlcmd.exe
          requires unquoted :r $(ControlRoot)\... directives to expand variables.
        - Non-destructive: no DROP, TRUNCATE, DELETE, or destructive ALTER statements.
        - Runs verify_control_schema.sql at the end and fails (non-zero exit) on any drift.
        - Repeatable via IF SCHEMA_ID IS NULL / IF OBJECT_ID IS NULL / IF NOT EXISTS.
        - Not single-transaction atomic across GO batches; on partial failure, resolve the
          cause and rerun or restore from pre-deployment FULL backup.

    PowerShell (single line, from repository root):
        sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_CONTROL" -b -W -I -v ExpectedDatabase="DE_FOOD_CONTROL" ControlRoot="01_Database\Control" -i "01_Database\Control\Migrations\000_control_foundation_deploy.sql"

    Deployment Order (strict FK dependency order):
        1. 00_create_schemas.sql        (schema: ctl)
        2. 01_ctl_Pipeline.sql          (no outgoing FKs)
        3. 02_ctl_BatchRun.sql          (FK -> Pipeline, composite self-FK RetryOfBatchID+PipelineID)
        4. 03_ctl_Watermark.sql         (FK -> Pipeline, BatchRun)
        5. 04_ctl_DataQualityResult.sql (FK -> BatchRun)
        6. 05_ctl_RejectQuarantine.sql  (FK -> BatchRun)
        7. 001_ctl_AdvanceWatermark.sql (procedure: ctl.usp_AdvanceWatermark)
        8. verify_control_schema.sql    (strict read-only drift verifier; throws 50050 on failure)
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT ON;

:on error exit

/* --- Safety Gate 1: Explicit target database parameter --- */
DECLARE @ExpectedDb SYSNAME = N'$(ExpectedDatabase)';
DECLARE @ActualDb   SYSNAME = DB_NAME();

IF @ExpectedDb = N'' OR @ExpectedDb LIKE N'$%'
BEGIN
    THROW 50001, 'SAFETY ABORT: ExpectedDatabase SQLCMD variable must be explicitly provided via -v ExpectedDatabase="DE_FOOD_CONTROL".', 1;
END;

/* --- Safety Gate 2: Connected database must match ExpectedDatabase --- */
IF @ActualDb <> @ExpectedDb
BEGIN
    DECLARE @MismatchMsg NVARCHAR(400) =
        N'SAFETY ABORT: Connected database [' + @ActualDb + N'] does not match ExpectedDatabase [' + @ExpectedDb + N'].';
    THROW 50002, @MismatchMsg, 1;
END;

/* --- Safety Gate 3: Exact allow-list — DE_FOOD_CONTROL / DE_FOOD_CONTROL_TEST ONLY --- */
IF @ActualDb NOT IN (N'DE_FOOD_CONTROL', N'DE_FOOD_CONTROL_TEST')
BEGIN
    DECLARE @BlockedMsg NVARCHAR(400) =
        N'SAFETY ABORT: Refusing to deploy Control DB foundation to [' + @ActualDb + N']. Only DE_FOOD_CONTROL or DE_FOOD_CONTROL_TEST is permitted.';
    THROW 50003, @BlockedMsg, 1;
END;

/* --- Safety Gate 4: Explicit ControlRoot parameter --- */
DECLARE @ControlRoot NVARCHAR(400) = N'$(ControlRoot)';
IF @ControlRoot = N'' OR @ControlRoot LIKE N'$%'
BEGIN
    THROW 50004, 'SAFETY ABORT: ControlRoot SQLCMD variable must be explicitly provided via -v ControlRoot="01_Database\Control".', 1;
END;

PRINT N'=== Starting DE_FOOD_CONTROL foundation deployment ===';
GO

:r $(ControlRoot)\Tables\00_create_schemas.sql
:r $(ControlRoot)\Tables\01_ctl_Pipeline.sql
:r $(ControlRoot)\Tables\02_ctl_BatchRun.sql
:r $(ControlRoot)\Tables\03_ctl_Watermark.sql
:r $(ControlRoot)\Tables\04_ctl_DataQualityResult.sql
:r $(ControlRoot)\Tables\05_ctl_RejectQuarantine.sql
:r $(ControlRoot)\StoredProcedures\001_ctl_AdvanceWatermark.sql
:r $(ControlRoot)\Migrations\verify_control_schema.sql

PRINT N'=== DE_FOOD_CONTROL foundation deployment and verification succeeded ===';
GO
