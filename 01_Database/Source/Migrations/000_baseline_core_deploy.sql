/*
    Migration / Baseline Deployment : 000_baseline_core_deploy.sql
    Target Database                 : Clean development database (e.g., DE_FOOD_SOURCE_DEV)
    Mode                            : SQLCMD mode required (sqlcmd -b -v ... -i ...)
    Safety                          :
        - Requires explicit ExpectedDatabase parameter; aborts if missing or mismatched.
        - Refuses execution against DE_FOOD_SOURCE unless AllowLiveBaseline=YES is explicitly passed.
        - Non-destructive: no DROP, TRUNCATE, or ALTER statements.
        - Runs verify_core_baseline.sql at the end and fails (non-zero exit) on any schema drift.

    Required SQLCMD Variables:
        ExpectedDatabase : Exact database name that DB_NAME() must match.
        SourceRoot       : Path to 01_Database\Source (relative to caller's CWD or absolute).

    Optional SQLCMD Variables:
        AllowLiveBaseline : Set to YES only when intentionally validating live DE_FOOD_SOURCE.
                            Leave unset / NO for all testing and development runs.

    Documented Command (run from repository root):
        sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W ^
               -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveBaseline="NO" ^
               -i "01_Database\Source\Migrations\000_baseline_core_deploy.sql"

    PowerShell (single line, from repository root):
        sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveBaseline="NO" -i "01_Database\Source\Migrations\000_baseline_core_deploy.sql"

    Deployment Order:
        0. 00_create_schemas.sql            (core, inventory, logistics, procurement, sales, staging)
        1. 01_core_DistributionCentre.sql   (no outgoing FKs)
        2. 02_core_Supplier.sql             (no outgoing FKs)
        3. 03_core_ProductCategory.sql      (self-referencing FK)
        4. 04_core_Customer.sql             (FK -> DistributionCentre)
        5. 05_core_Product.sql              (FK -> ProductCategory, Supplier)
        6. verify_core_baseline.sql         (strict drift & integrity gate; throws on failure)
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

:on error exit

/* --- Safety Gate 1: Explicit target database validation --- */
DECLARE @ExpectedDb SYSNAME = N'$(ExpectedDatabase)';
DECLARE @ActualDb   SYSNAME = DB_NAME();
DECLARE @AllowLive  NVARCHAR(32) = UPPER(LTRIM(RTRIM(N'$(AllowLiveBaseline)')));

IF @ExpectedDb = N'' OR @ExpectedDb LIKE N'$%'
BEGIN
    THROW 50001, 'SAFETY ABORT: ExpectedDatabase SQLCMD variable must be explicitly provided via -v ExpectedDatabase="<db>".', 1;
END;

IF @ActualDb <> @ExpectedDb
BEGIN
    DECLARE @MismatchMsg NVARCHAR(400) =
        N'SAFETY ABORT: Connected database [' + @ActualDb + N'] does not match ExpectedDatabase [' + @ExpectedDb + N'].';
    THROW 50002, @MismatchMsg, 1;
END;

/* --- Safety Gate 2: Block accidental baseline execution on live DE_FOOD_SOURCE --- */
IF @ActualDb = N'DE_FOOD_SOURCE' AND @AllowLive <> N'YES'
BEGIN
    THROW 50003, 'SAFETY ABORT: Refusing to run baseline deployment against DE_FOOD_SOURCE. Use a dedicated dev DB (e.g., DE_FOOD_SOURCE_DEV).', 1;
END;

/* --- Safety Gate 3: Explicit SourceRoot validation --- */
DECLARE @SourceRoot NVARCHAR(400) = N'$(SourceRoot)';
IF @SourceRoot = N'' OR @SourceRoot LIKE N'$%'
BEGIN
    THROW 50004, 'SAFETY ABORT: SourceRoot SQLCMD variable must be explicitly provided via -v SourceRoot="01_Database\Source".', 1;
END;

PRINT N'=== Starting baseline core deployment ===';
PRINT N'Target database : ' + @ActualDb + N' (verified against ExpectedDatabase)';
PRINT N'SourceRoot      : ' + @SourceRoot;
GO

:r $(SourceRoot)\Tables\00_create_schemas.sql
:r $(SourceRoot)\Tables\01_core_DistributionCentre.sql
:r $(SourceRoot)\Tables\02_core_Supplier.sql
:r $(SourceRoot)\Tables\03_core_ProductCategory.sql
:r $(SourceRoot)\Tables\04_core_Customer.sql
:r $(SourceRoot)\Tables\05_core_Product.sql

PRINT N'=== Running strict post-deployment baseline verification ===';
:r $(SourceRoot)\Migrations\verify_core_baseline.sql

PRINT N'=== Baseline core deployment and verification PASSED ===';
GO
