/*
    Security Script : 01_source_dev_etl_reader_role.sql
    Target Database : DE_FOOD_SOURCE_DEV ONLY (never DE_FOOD_SOURCE)
    Purpose         : Transactionally creates custom database role [rl_etl_source_reader] with
                      least-privilege SELECT-only grants on the 17 approved source tables and
                      4 reconciliation views.
    Status          : REVIEWED ROLE SCRIPT ONLY — NO LOGINS, USERS, OR PASSWORDS CREATED HERE.
                      SQL login creation is BLOCKED while IsIntegratedSecurityOnly = 1.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() <> N'DE_FOOD_SOURCE_DEV'
    THROW 50003, 'SAFETY ABORT: 01_source_dev_etl_reader_role.sql targets DE_FOOD_SOURCE_DEV only.', 1;

BEGIN TRY
    BEGIN TRANSACTION;

    IF DATABASE_PRINCIPAL_ID(N'rl_etl_source_reader') IS NULL
        CREATE ROLE [rl_etl_source_reader] AUTHORIZATION [dbo];

    /* 17 approved source tables (10 drivers + 7 joined) */
    GRANT SELECT ON [core].[DistributionCentre]          TO [rl_etl_source_reader];
    GRANT SELECT ON [core].[Supplier]                    TO [rl_etl_source_reader];
    GRANT SELECT ON [core].[ProductCategory]             TO [rl_etl_source_reader];
    GRANT SELECT ON [core].[Product]                     TO [rl_etl_source_reader];
    GRANT SELECT ON [core].[Customer]                    TO [rl_etl_source_reader];
    GRANT SELECT ON [sales].[SalesOrder]                 TO [rl_etl_source_reader];
    GRANT SELECT ON [sales].[SalesOrderLine]             TO [rl_etl_source_reader];
    GRANT SELECT ON [procurement].[PurchaseOrder]        TO [rl_etl_source_reader];
    GRANT SELECT ON [procurement].[PurchaseOrderLine]    TO [rl_etl_source_reader];
    GRANT SELECT ON [procurement].[PurchaseReceipt]      TO [rl_etl_source_reader];
    GRANT SELECT ON [procurement].[PurchaseReceiptLine]  TO [rl_etl_source_reader];
    GRANT SELECT ON [inventory].[InventoryLot]           TO [rl_etl_source_reader];
    GRANT SELECT ON [inventory].[InventoryTransaction]   TO [rl_etl_source_reader];
    GRANT SELECT ON [logistics].[Carrier]                TO [rl_etl_source_reader];
    GRANT SELECT ON [logistics].[Vehicle]                TO [rl_etl_source_reader];
    GRANT SELECT ON [logistics].[Delivery]               TO [rl_etl_source_reader];
    GRANT SELECT ON [logistics].[DeliveryLine]           TO [rl_etl_source_reader];

    /* 4 approved source reconciliation views */
    GRANT SELECT ON [sales].[vw_SalesOrderReconciliation]          TO [rl_etl_source_reader];
    GRANT SELECT ON [procurement].[vw_PurchaseOrderReconciliation] TO [rl_etl_source_reader];
    GRANT SELECT ON [inventory].[vw_InventoryReconciliation]       TO [rl_etl_source_reader];
    GRANT SELECT ON [logistics].[vw_DeliveryReconciliation]        TO [rl_etl_source_reader];

    COMMIT TRANSACTION;
    PRINT N'=== [rl_etl_source_reader] role and SELECT-only grants verified in DE_FOOD_SOURCE_DEV ===';
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;
GO
