/*
    Migration / Deployment : 001a_control_fix_advance_watermark.sql
    Target Databases       : DE_FOOD_CONTROL or DE_FOOD_CONTROL_TEST ONLY
    Mode                   : SQLCMD mode required (sqlcmd -b -I -v ... -i ...)
    Purpose                : Idempotent corrective migration redeploying
                             [ctl].[usp_AdvanceWatermark] with the fixed COMPOSITE_TS_PK
                             same-timestamp tie-break comparison
                             (@NewSecondaryKey < ISNULL(@CurSecondaryKey, -9223372036854775808))
                             and verifying via verify_control_schema.sql.
    Safety                 :
        - Requires explicit ExpectedDatabase (50001).
        - Fails immediately if DB_NAME() <> ExpectedDatabase (50002).
        - Exact two-database allow-list: DE_FOOD_CONTROL, DE_FOOD_CONTROL_TEST (50003).
        - Requires explicit ControlRoot parameter with no spaces (50004).
        - Non-destructive: CREATE OR ALTER PROCEDURE + read-only verification.

    PowerShell (from repository root):
        sqlcmd -S "localhost\DEPROJECT_RE" -E -C -d "DE_FOOD_CONTROL_TEST" -b -W -I -v ExpectedDatabase="DE_FOOD_CONTROL_TEST" ControlRoot="01_Database\Control" -i "01_Database\Control\Migrations\001a_control_fix_advance_watermark.sql"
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
    THROW 50001, 'SAFETY ABORT: ExpectedDatabase SQLCMD variable must be explicitly provided.', 1;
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
        N'SAFETY ABORT: Refusing to deploy Control DB watermark fix to [' + @ActualDb + N']. Only DE_FOOD_CONTROL or DE_FOOD_CONTROL_TEST is permitted.';
    THROW 50003, @BlockedMsg, 1;
END;

/* --- Safety Gate 4: Explicit ControlRoot parameter --- */
DECLARE @ControlRoot NVARCHAR(400) = N'$(ControlRoot)';
IF @ControlRoot = N'' OR @ControlRoot LIKE N'$%'
BEGIN
    THROW 50004, 'SAFETY ABORT: ControlRoot SQLCMD variable must be explicitly provided via -v ControlRoot="01_Database\Control".', 1;
END;

PRINT N'=== Deploying [ctl].[usp_AdvanceWatermark] composite tie-break fix to ' + @ActualDb + N' ===';
GO

:r $(ControlRoot)\StoredProcedures\001_ctl_AdvanceWatermark.sql
:r $(ControlRoot)\Migrations\verify_control_schema.sql

PRINT N'=== [ctl].[usp_AdvanceWatermark] corrective migration and verification succeeded ===';
GO
