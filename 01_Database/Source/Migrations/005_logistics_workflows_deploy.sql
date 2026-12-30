/*
    Migration / Deployment : 005_logistics_workflows_deploy.sql
    Target Database        : DE_FOOD_SOURCE_DEV (refuses DE_FOOD_SOURCE unless AllowLiveDeploy=YES)
    Mode                   : SQLCMD mode required (sqlcmd -b -v ... -i ...)
    Safety                 :
        - Requires ExpectedDatabase, SourceRoot; blocks DE_FOOD_SOURCE without AllowLiveDeploy=YES.
        - Validates all prerequisite core, sales, inventory, and logistics tables exist.
        - Deploys logistics.usp_DispatchDelivery and logistics.usp_ConfirmDelivery via CREATE OR ALTER.
        - Runs verify_logistics_schema.sql at the end (fails non-zero on drift).
        - Non-destructive; idempotently rerunnable. NOT single-transaction atomic across GO batches.

    PowerShell (single line, from repository root):
        sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveDeploy="NO" -i "01_Database\Source\Migrations\005_logistics_workflows_deploy.sql"
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT ON;

:on error exit

/* --- Safety Gate 1: Explicit target database validation --- */
DECLARE @ExpectedDb SYSNAME      = N'$(ExpectedDatabase)';
DECLARE @ActualDb   SYSNAME      = DB_NAME();
DECLARE @AllowLive  NVARCHAR(32) = UPPER(LTRIM(RTRIM(N'$(AllowLiveDeploy)')));

IF @ExpectedDb = N'' OR @ExpectedDb LIKE N'$%'
    THROW 50001, 'SAFETY ABORT: ExpectedDatabase SQLCMD variable must be explicitly provided via -v ExpectedDatabase="<db>".', 1;

IF @ActualDb <> @ExpectedDb
BEGIN
    DECLARE @MismatchMsg NVARCHAR(400) =
        N'SAFETY ABORT: Connected database [' + @ActualDb + N'] does not match ExpectedDatabase [' + @ExpectedDb + N'].';
    THROW 50002, @MismatchMsg, 1;
END;

/* --- Safety Gate 2: Block accidental deployment to live DE_FOOD_SOURCE --- */
IF @ActualDb = N'DE_FOOD_SOURCE' AND @AllowLive <> N'YES'
    THROW 50003, 'SAFETY ABORT: Refusing to deploy logistics workflows to DE_FOOD_SOURCE without explicit AllowLiveDeploy=YES.', 1;

/* --- Safety Gate 3: Explicit SourceRoot validation --- */
DECLARE @SourceRoot NVARCHAR(400) = N'$(SourceRoot)';
IF @SourceRoot = N'' OR @SourceRoot LIKE N'$%'
    THROW 50004, 'SAFETY ABORT: SourceRoot SQLCMD variable must be explicitly provided via -v SourceRoot="01_Database\Source".', 1;

/* --- Safety Gate 4: Confirm prerequisite objects exist --- */
IF OBJECT_ID(N'[logistics].[Delivery]', N'U') IS NULL
   OR OBJECT_ID(N'[logistics].[DeliveryLine]', N'U') IS NULL
   OR OBJECT_ID(N'[logistics].[DeliveryEvent]', N'U') IS NULL
   OR OBJECT_ID(N'[sales].[SalesOrder]', N'U') IS NULL
   OR OBJECT_ID(N'[sales].[SalesOrderLine]', N'U') IS NULL
   OR OBJECT_ID(N'[inventory].[InventoryLot]', N'U') IS NULL
   OR OBJECT_ID(N'[inventory].[InventoryBalance]', N'U') IS NULL
   OR OBJECT_ID(N'[inventory].[InventoryTransaction]', N'U') IS NULL
BEGIN
    THROW 50005, 'PREREQUISITE ABORT: Required logistics, sales, or inventory tables are missing.', 1;
END;

PRINT N'=== Starting logistics workflows deployment ===';
PRINT N'Target database : ' + @ActualDb + N' (verified against ExpectedDatabase)';
PRINT N'SourceRoot      : ' + @SourceRoot;
GO

:r $(SourceRoot)\StoredProcedures\004_logistics_DispatchDelivery.sql
:r $(SourceRoot)\StoredProcedures\005_logistics_ConfirmDelivery.sql

PRINT N'=== Running strict post-deployment logistics verification ===';
:r $(SourceRoot)\Migrations\verify_logistics_schema.sql

PRINT N'=== Logistics workflows deployment and verification PASSED ===';
GO
