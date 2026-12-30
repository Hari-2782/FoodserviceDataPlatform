/*
    Migration / Deployment : 001_sales_schema_deploy.sql
    Target Database        : Clean dev database containing core baseline (e.g., DE_FOOD_SOURCE_DEV)
    Mode                   : SQLCMD mode required (sqlcmd -b -v ... -i ...)
    Safety                 :
        - Requires explicit ExpectedDatabase parameter; aborts if missing or mismatched.
        - Refuses execution against DE_FOOD_SOURCE unless AllowLiveDeploy=YES is explicitly passed.
        - Non-destructive: no DROP, TRUNCATE, or ALTER statements on core or existing sales tables.
        - Runs verify_sales_schema.sql at the end and fails (non-zero exit) on any drift.
        - Failure & recovery model: fail-fast (:on error exit) and idempotently rerunnable via
          IF ... IS NULL guards. NOT single-transaction atomic across GO-separated batches.
          If a run fails partway through, inspect the error, resolve the root cause, and rerun
          the script against the same database; the post-deployment gate confirms full parity.

    PowerShell (single line, from repository root):
        sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveDeploy="NO" -i "01_Database\Source\Migrations\001_sales_schema_deploy.sql"

    Deployment Order:
        1. 06_sales_SalesOrder.sql           (FK -> core.Customer, core.DistributionCentre)
        2. 07_sales_SalesOrderLine.sql       (FK -> sales.SalesOrder, core.Product)
        3. vw_SalesOrderReconciliation.sql   (header-vs-line reconciliation view)
        4. verify_sales_schema.sql           (strict drift & integrity gate; throws on failure)
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

:on error exit

/* --- Safety Gate 1: Explicit target database validation --- */
DECLARE @ExpectedDb SYSNAME      = N'$(ExpectedDatabase)';
DECLARE @ActualDb   SYSNAME      = DB_NAME();
DECLARE @AllowLive  NVARCHAR(32) = UPPER(LTRIM(RTRIM(N'$(AllowLiveDeploy)')));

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

/* --- Safety Gate 2: Block accidental deployment to live DE_FOOD_SOURCE --- */
IF @ActualDb = N'DE_FOOD_SOURCE' AND @AllowLive <> N'YES'
BEGIN
    THROW 50003, 'SAFETY ABORT: Refusing to deploy sales schema to DE_FOOD_SOURCE without explicit AllowLiveDeploy=YES.', 1;
END;

/* --- Safety Gate 3: Explicit SourceRoot validation --- */
DECLARE @SourceRoot NVARCHAR(400) = N'$(SourceRoot)';
IF @SourceRoot = N'' OR @SourceRoot LIKE N'$%'
BEGIN
    THROW 50004, 'SAFETY ABORT: SourceRoot SQLCMD variable must be explicitly provided via -v SourceRoot="01_Database\Source".', 1;
END;

/* --- Safety Gate 4: Confirm core prerequisite tables exist --- */
IF OBJECT_ID(N'[core].[Customer]', N'U') IS NULL
   OR OBJECT_ID(N'[core].[DistributionCentre]', N'U') IS NULL
   OR OBJECT_ID(N'[core].[Product]', N'U') IS NULL
BEGIN
    THROW 50005, 'PREREQUISITE ABORT: Required core tables (Customer, DistributionCentre, Product) are missing. Deploy core baseline first.', 1;
END;

PRINT N'=== Starting sales schema deployment ===';
PRINT N'Target database : ' + @ActualDb + N' (verified against ExpectedDatabase)';
PRINT N'SourceRoot      : ' + @SourceRoot;
GO

:r $(SourceRoot)\Tables\06_sales_SalesOrder.sql
:r $(SourceRoot)\Tables\07_sales_SalesOrderLine.sql
:r $(SourceRoot)\Views\vw_SalesOrderReconciliation.sql

PRINT N'=== Running strict post-deployment sales schema verification ===';
:r $(SourceRoot)\Migrations\verify_sales_schema.sql

PRINT N'=== Sales schema deployment and verification PASSED ===';
GO
