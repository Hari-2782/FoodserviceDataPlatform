/*
    Migration / Deployment : 003_inventory_schema_deploy.sql
    Target Database        : Clean dev database containing core & procurement baselines (e.g., DE_FOOD_SOURCE_DEV)
    Mode                   : SQLCMD mode required (sqlcmd -b -v ... -i ...)
    Safety                 :
        - Requires explicit ExpectedDatabase parameter; aborts if missing or mismatched.
        - Refuses execution against DE_FOOD_SOURCE unless AllowLiveDeploy=YES is explicitly passed.
        - Non-destructive: no DROP, TRUNCATE, or ALTER statements on core, sales, procurement, or existing inventory tables.
        - Preserves existing fixture/test data; all table scripts guard with IF OBJECT_ID IS NULL.
        - Runs verify_inventory_schema.sql at the end and fails (non-zero exit) on any drift.
        - Failure & recovery model: fail-fast (:on error exit) and idempotently rerunnable via
          IF ... IS NULL guards and CREATE OR ALTER for view/procedure objects.
          NOT single-transaction atomic across GO-separated batches.
          If a run fails partway through, inspect the error, resolve the root cause, and rerun
          the script against the same database; the post-deployment gate confirms full parity.

    PowerShell (single line, from repository root):
        sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveDeploy="NO" -i "01_Database\Source\Migrations\003_inventory_schema_deploy.sql"

    Deployment Order (strict FK dependency order):
        1. 12_inventory_InventoryLot.sql          (FK -> core.Product, core.DistributionCentre)
        2. 13_inventory_InventoryBalance.sql      (FK -> inventory.InventoryLot)
        3. 15_inventory_StockAdjustment.sql       (FK -> inventory.InventoryLot)
        4. 16_inventory_StockTransfer.sql         (FK -> core.DistributionCentre)
        5. 17_inventory_StockTransferLine.sql     (FK -> StockTransfer, InventoryLot)
        6. 14_inventory_InventoryTransaction.sql  (FK -> InventoryLot; references 15/16/17 domain documents)
        7. 003_inventory_PostPurchaseReceipt.sql  (stored procedure: inventory.usp_PostPurchaseReceipt)
        8. vw_InventoryReconciliation.sql         (view: inventory.vw_InventoryReconciliation)
        9. verify_inventory_schema.sql            (strict drift & integrity gate; throws on failure)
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
    THROW 50003, 'SAFETY ABORT: Refusing to deploy inventory schema to DE_FOOD_SOURCE without explicit AllowLiveDeploy=YES.', 1;
END;

/* --- Safety Gate 3: Explicit SourceRoot validation --- */
DECLARE @SourceRoot NVARCHAR(400) = N'$(SourceRoot)';
IF @SourceRoot = N'' OR @SourceRoot LIKE N'$%'
BEGIN
    THROW 50004, 'SAFETY ABORT: SourceRoot SQLCMD variable must be explicitly provided via -v SourceRoot="01_Database\Source".', 1;
END;

/* --- Safety Gate 4: Confirm core & procurement prerequisite tables exist --- */
IF OBJECT_ID(N'[core].[DistributionCentre]', N'U') IS NULL
   OR OBJECT_ID(N'[core].[Product]', N'U') IS NULL
   OR OBJECT_ID(N'[procurement].[PurchaseOrder]', N'U') IS NULL
   OR OBJECT_ID(N'[procurement].[PurchaseOrderLine]', N'U') IS NULL
   OR OBJECT_ID(N'[procurement].[PurchaseReceipt]', N'U') IS NULL
   OR OBJECT_ID(N'[procurement].[PurchaseReceiptLine]', N'U') IS NULL
BEGIN
    THROW 50005, 'PREREQUISITE ABORT: Required core/procurement tables are missing. Deploy core and procurement baselines first.', 1;
END;

PRINT N'=== Starting inventory schema deployment ===';
PRINT N'Target database : ' + @ActualDb + N' (verified against ExpectedDatabase)';
PRINT N'SourceRoot      : ' + @SourceRoot;
GO

:r $(SourceRoot)\Tables\12_inventory_InventoryLot.sql
:r $(SourceRoot)\Tables\13_inventory_InventoryBalance.sql
:r $(SourceRoot)\Tables\15_inventory_StockAdjustment.sql
:r $(SourceRoot)\Tables\16_inventory_StockTransfer.sql
:r $(SourceRoot)\Tables\17_inventory_StockTransferLine.sql
:r $(SourceRoot)\Tables\14_inventory_InventoryTransaction.sql
:r $(SourceRoot)\StoredProcedures\003_inventory_PostPurchaseReceipt.sql
:r $(SourceRoot)\Views\vw_InventoryReconciliation.sql

PRINT N'=== Running strict post-deployment inventory schema verification ===';
:r $(SourceRoot)\Migrations\verify_inventory_schema.sql

PRINT N'=== Inventory schema deployment and verification PASSED ===';
GO
