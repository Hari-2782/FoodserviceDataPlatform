/*
    Migration / Deployment : 004_logistics_schema_deploy.sql
    Target Database        : Dev database containing core, sales, and inventory baselines (e.g., DE_FOOD_SOURCE_DEV)
    Mode                   : SQLCMD mode required (sqlcmd -b -v ... -i ...)
    Safety                 :
        - Requires explicit ExpectedDatabase parameter; aborts if missing or mismatched (50001 / 50002).
        - Refuses execution against DE_FOOD_SOURCE unless AllowLiveDeploy=YES is explicitly passed (50003).
        - Requires explicit SourceRoot parameter; aborts if missing or unexpanded (50004).
        - Validates all prerequisite schemas and tables exist before making changes (50005).
        - Runs atomic additive Sales migration 004a_sales_add_order_line_uq.sql (50045-50047 on conflict).
        - Non-destructive: no DROP, TRUNCATE, or destructive ALTER statements.
        - Runs verify_logistics_schema.sql at the end and fails (non-zero exit) on any drift.
        - Failure & recovery model:
            * 004a_sales_add_order_line_uq.sql is single-transaction atomic (BEGIN TRAN / TRY / CATCH).
            * Overall 004_logistics_schema_deploy.sql is fail-fast (:on error exit) and idempotently
              rerunnable via IF OBJECT_ID IS NULL and CREATE OR ALTER. It is NOT single-transaction
              atomic across GO-separated batches.
            * On partial failure, inspect the error, fix the root cause, and rerun this script;
              existing compatible objects are preserved and incompatible definitions fail verification.

    PowerShell (single line, from repository root):
        sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveDeploy="NO" -i "01_Database\Source\Migrations\004_logistics_schema_deploy.sql"

    Deployment Order (strict FK dependency order):
        1. 004a_sales_add_order_line_uq.sql    (additive atomic Sales composite UQs)
        2. 18_logistics_Carrier.sql            (no outgoing FKs)
        3. 19_logistics_Vehicle.sql            (FK -> Carrier, core.DistributionCentre)
        4. 20_logistics_Delivery.sql           (FK -> SalesOrder, Customer, DistributionCentre, Carrier, Vehicle)
        5. 21_logistics_DeliveryLine.sql       (Composite FKs -> Delivery, SalesOrderLine; FK -> InventoryLot)
        6. 22_logistics_DeliveryEvent.sql      (FK -> Delivery)
        7. vw_DeliveryReconciliation.sql       (view: logistics.vw_DeliveryReconciliation)
        8. verify_logistics_schema.sql         (strict drift & integrity gate; throws 50050 on failure)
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
    THROW 50003, 'SAFETY ABORT: Refusing to deploy logistics schema to DE_FOOD_SOURCE without explicit AllowLiveDeploy=YES.', 1;
END;

/* --- Safety Gate 3: Explicit SourceRoot validation --- */
DECLARE @SourceRoot NVARCHAR(400) = N'$(SourceRoot)';
IF @SourceRoot = N'' OR @SourceRoot LIKE N'$%'
BEGIN
    THROW 50004, 'SAFETY ABORT: SourceRoot SQLCMD variable must be explicitly provided via -v SourceRoot="01_Database\Source".', 1;
END;

/* --- Safety Gate 4: Validate required schemas and prerequisite tables --- */
IF SCHEMA_ID(N'core') IS NULL
   OR SCHEMA_ID(N'sales') IS NULL
   OR SCHEMA_ID(N'inventory') IS NULL
   OR OBJECT_ID(N'[core].[DistributionCentre]', N'U') IS NULL
   OR OBJECT_ID(N'[core].[Customer]', N'U') IS NULL
   OR OBJECT_ID(N'[core].[Product]', N'U') IS NULL
   OR OBJECT_ID(N'[sales].[SalesOrder]', N'U') IS NULL
   OR OBJECT_ID(N'[sales].[SalesOrderLine]', N'U') IS NULL
   OR OBJECT_ID(N'[inventory].[InventoryLot]', N'U') IS NULL
BEGIN
    THROW 50005, 'PREREQUISITE ABORT: Required schemas/tables (core, sales, inventory) are missing. Deploy core, sales, and inventory baselines first.', 1;
END;

/* --- Safety Gate 5: Ensure logistics schema exists --- */
IF SCHEMA_ID(N'logistics') IS NULL
    EXEC (N'CREATE SCHEMA [logistics] AUTHORIZATION [dbo];');

PRINT N'=== Starting logistics schema deployment ===';
PRINT N'Target database : ' + @ActualDb + N' (verified against ExpectedDatabase)';
PRINT N'SourceRoot      : ' + @SourceRoot;
GO

/* Step 1: Atomic additive Sales composite unique constraints (Option A) */
:r $(SourceRoot)\Migrations\004a_sales_add_order_line_uq.sql

/* Steps 2-6: Logistics tables in strict FK dependency order */
:r $(SourceRoot)\Tables\18_logistics_Carrier.sql
:r $(SourceRoot)\Tables\19_logistics_Vehicle.sql
:r $(SourceRoot)\Tables\20_logistics_Delivery.sql
:r $(SourceRoot)\Tables\21_logistics_DeliveryLine.sql
:r $(SourceRoot)\Tables\22_logistics_DeliveryEvent.sql

/* Step 7: Delivery reconciliation view */
:r $(SourceRoot)\Views\vw_DeliveryReconciliation.sql

/* Step 8: Strict post-deployment schema verification (fails non-zero on drift) */
PRINT N'=== Running strict post-deployment logistics schema verification ===';
:r $(SourceRoot)\Migrations\verify_logistics_schema.sql

PRINT N'=== Logistics schema deployment and verification PASSED ===';
GO
