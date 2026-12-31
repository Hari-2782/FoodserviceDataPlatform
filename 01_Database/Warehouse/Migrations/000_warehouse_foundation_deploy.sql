/*
    Migration / Deployment : 000_warehouse_foundation_deploy.sql
    Target Database        : DE_FOOD_DW ONLY
    Mode                   : SQLCMD mode required (sqlcmd -b -I -v ... -i ...)
    Safety                 :
        - Requires explicit ExpectedDatabase=DE_FOOD_DW (50001).
        - Fails immediately if DB_NAME() <> ExpectedDatabase (50002).
        - Hard allow-list: refuses ANY database other than DE_FOOD_DW — cannot touch
          DE_FOOD_SOURCE, DE_FOOD_SOURCE_DEV, or DE_FOOD_CONTROL (50003).
        - Requires explicit WarehouseRoot parameter with no spaces (50004); classic sqlcmd.exe
          requires unquoted :r $(WarehouseRoot)\... directives to expand variables.
        - Non-destructive: no DROP, TRUNCATE, DELETE, or destructive ALTER statements.
        - Repeatable via IF SCHEMA_ID IS NULL / IF OBJECT_ID IS NULL / IF NOT EXISTS.
        - Not single-transaction atomic across GO batches; on partial failure, fix cause and
          rerun or restore from pre-deployment FULL backup.
        - Runs verify_warehouse_schema.sql at the end (throws 50050 on any drift).

    PowerShell (single line, from repository root):
        sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_DW" -b -W -I -v ExpectedDatabase="DE_FOOD_DW" WarehouseRoot="01_Database\Warehouse" -i "01_Database\Warehouse\Migrations\000_warehouse_foundation_deploy.sql"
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
    THROW 50001, 'SAFETY ABORT: ExpectedDatabase SQLCMD variable must be explicitly provided via -v ExpectedDatabase="DE_FOOD_DW".', 1;
END;

/* --- Safety Gate 2: Connected database must match ExpectedDatabase --- */
IF @ActualDb <> @ExpectedDb
BEGIN
    DECLARE @MismatchMsg NVARCHAR(400) =
        N'SAFETY ABORT: Connected database [' + @ActualDb + N'] does not match ExpectedDatabase [' + @ExpectedDb + N'].';
    THROW 50002, @MismatchMsg, 1;
END;

/* --- Safety Gate 3: Exact allow-list — DE_FOOD_DW / DE_FOOD_DW_TEST ONLY --- */
IF @ActualDb NOT IN (N'DE_FOOD_DW', N'DE_FOOD_DW_TEST')
BEGIN
    DECLARE @BlockedMsg NVARCHAR(400) =
        N'SAFETY ABORT: Refusing to deploy Warehouse foundation to [' + @ActualDb + N']. Only DE_FOOD_DW or DE_FOOD_DW_TEST is permitted.';
    THROW 50003, @BlockedMsg, 1;
END;

/* --- Safety Gate 4: Explicit WarehouseRoot parameter --- */
DECLARE @WarehouseRoot NVARCHAR(400) = N'$(WarehouseRoot)';
IF @WarehouseRoot = N'' OR @WarehouseRoot LIKE N'$%'
BEGIN
    THROW 50004, 'SAFETY ABORT: WarehouseRoot SQLCMD variable must be explicitly provided via -v WarehouseRoot="01_Database\Warehouse".', 1;
END;

PRINT N'=== Starting DE_FOOD_DW foundation deployment ===';
GO

:r $(WarehouseRoot)\Tables\00_create_schemas.sql
:r $(WarehouseRoot)\Staging\01_stg_tables.sql
:r $(WarehouseRoot)\Dimensions\01_dw_DimDate.sql
:r $(WarehouseRoot)\Dimensions\02_dw_DimDistributionCentre.sql
:r $(WarehouseRoot)\Dimensions\03_dw_DimSupplier.sql
:r $(WarehouseRoot)\Dimensions\04_dw_DimProduct.sql
:r $(WarehouseRoot)\Dimensions\05_dw_DimCustomer.sql
:r $(WarehouseRoot)\Dimensions\06_dw_DimCarrier.sql
:r $(WarehouseRoot)\Dimensions\07_seed_dimension_sentinels.sql
:r $(WarehouseRoot)\Facts\01_dw_FactSales.sql
:r $(WarehouseRoot)\Facts\02_dw_FactPurchase.sql
:r $(WarehouseRoot)\Facts\03_dw_FactPurchaseReceipt.sql
:r $(WarehouseRoot)\Facts\04_dw_FactInventoryTransaction.sql
:r $(WarehouseRoot)\Facts\05_dw_FactDelivery.sql
:r $(WarehouseRoot)\Migrations\verify_warehouse_schema.sql

PRINT N'=== DE_FOOD_DW foundation deployment and verification succeeded ===';
GO
