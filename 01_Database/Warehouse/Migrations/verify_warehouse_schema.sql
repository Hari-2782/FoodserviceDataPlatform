/*
    Verification Script : verify_warehouse_schema.sql
    Target Database     : DE_FOOD_DW ONLY
    Purpose             : Strictly read-only schema, metadata, and seed verifier for stg/dw/mart.
                          Validates object counts, unexpected objects, ALL 486 columns,
                          ALL 21 PKs, ALL 10 UQs, ALL 30 FKs (enabled & trusted),
                          ALL 18 CHECKs (enabled & trusted + SQL Server 2025 normalized OR form),
                          ALL 37 DEFAULTs, ALL 21 NC indexes (separate KeyAgg/IncAgg CTEs
                          to avoid Msg 8711), DimDate row count (4,020), and all dimension sentinels.
                          Throws 50050 on any drift.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;

DECLARE @ActualDb SYSNAME = DB_NAME();
IF @ActualDb NOT IN (N'DE_FOOD_DW', N'DE_FOOD_DW_TEST')
BEGIN
    DECLARE @DbMsg NVARCHAR(400) =
        N'SAFETY ABORT: verify_warehouse_schema.sql targets DE_FOOD_DW or DE_FOOD_DW_TEST only (connected: [' + @ActualDb + N']).';
    THROW 50003, @DbMsg, 1;
END;

PRINT N'=== Warehouse Database Verification: ' + @ActualDb + N' ===';
DECLARE @Issues INT = 0;

/* --- 1. Summary counts --- */
DECLARE @Checks TABLE ([CheckName] NVARCHAR(80) NOT NULL, [ExpectedCount] INT NOT NULL, [ActualCount] INT NOT NULL);
INSERT INTO @Checks VALUES
    (N'Schemas (stg, dw, mart)', 3, (SELECT COUNT(*) FROM sys.schemas WHERE name IN (N'stg', N'dw', N'mart'))),
    (N'Staging Tables (stg)', 10, (SELECT COUNT(*) FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = N'stg')),
    (N'Warehouse Tables (dw)', 11, (SELECT COUNT(*) FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = N'dw')),
    (N'Staging Foreign Keys (must be 0)', 0, (SELECT COUNT(*) FROM sys.foreign_keys fk JOIN sys.tables t ON t.object_id = fk.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'stg')),
    (N'Unexpected Views (stg/dw/mart)', 0, (SELECT COUNT(*) FROM sys.views v JOIN sys.schemas s ON v.schema_id = s.schema_id WHERE s.name IN (N'stg', N'dw', N'mart'))),
    (N'Unexpected Procedures (stg/dw/mart)', 0, (SELECT COUNT(*) FROM sys.procedures p JOIN sys.schemas s ON p.schema_id = s.schema_id WHERE s.name IN (N'stg', N'dw', N'mart'))),
    (N'Columns (stg/dw)', 486, (SELECT COUNT(*) FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name IN (N'stg', N'dw'))),
    (N'Primary Keys (stg/dw)', 21, (SELECT COUNT(*) FROM sys.key_constraints kc JOIN sys.tables t ON t.object_id = kc.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name IN (N'stg', N'dw') AND kc.type = 'PK')),
    (N'Unique Constraints (stg/dw)', 10, (SELECT COUNT(*) FROM sys.key_constraints kc JOIN sys.tables t ON t.object_id = kc.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name IN (N'stg', N'dw') AND kc.type = 'UQ')),
    (N'Foreign Keys Enabled & Trusted (dw)', 30, (SELECT COUNT(*) FROM sys.foreign_keys fk JOIN sys.tables t ON t.object_id = fk.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'dw' AND fk.is_disabled = 0 AND fk.is_not_trusted = 0)),
    (N'Disabled/Untrusted FKs (dw)', 0, (SELECT COUNT(*) FROM sys.foreign_keys fk JOIN sys.tables t ON t.object_id = fk.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'dw' AND (fk.is_disabled = 1 OR fk.is_not_trusted = 1))),
    (N'CHECK Constraints Enabled & Trusted (dw)', 18, (SELECT COUNT(*) FROM sys.check_constraints ck JOIN sys.tables t ON t.object_id = ck.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'dw' AND ck.is_disabled = 0 AND ck.is_not_trusted = 0)),
    (N'Disabled/Untrusted CHECKs (dw)', 0, (SELECT COUNT(*) FROM sys.check_constraints ck JOIN sys.tables t ON t.object_id = ck.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'dw' AND (ck.is_disabled = 1 OR ck.is_not_trusted = 1))),
    (N'DEFAULT Constraints (stg/dw)', 37, (SELECT COUNT(*) FROM sys.default_constraints dc JOIN sys.tables t ON t.object_id = dc.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name IN (N'stg', N'dw'))),
    (N'Nonclustered Indexes (stg/dw, non-UQ)', 21, (SELECT COUNT(*) FROM sys.indexes i JOIN sys.tables t ON t.object_id = i.object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name IN (N'stg', N'dw') AND i.type = 2 AND i.is_primary_key = 0 AND i.is_unique_constraint = 0)),
    (N'DimDate Rows (2020-2030 + 2 sentinels)', 4020, (SELECT COUNT(*) FROM [dw].[DimDate])),
    (N'Dim Sentinels (-1/-2 across 5 IDENTITY dims)', 10, (
        (SELECT COUNT(*) FROM [dw].[DimDistributionCentre] WHERE [DistributionCentreKey] IN (-1, -2)) +
        (SELECT COUNT(*) FROM [dw].[DimSupplier] WHERE [SupplierKey] IN (-1, -2)) +
        (SELECT COUNT(*) FROM [dw].[DimProduct] WHERE [ProductKey] IN (-1, -2)) +
        (SELECT COUNT(*) FROM [dw].[DimCustomer] WHERE [CustomerKey] IN (-1, -2)) +
        (SELECT COUNT(*) FROM [dw].[DimCarrier] WHERE [CarrierKey] IN (-1, -2))
    ));

SELECT [CheckName], [ExpectedCount], [ActualCount],
       CASE WHEN [ExpectedCount] = [ActualCount] THEN N'PASS' ELSE N'FAIL' END AS [Status]
FROM @Checks;
SELECT @Issues += COUNT(*) FROM @Checks WHERE [ExpectedCount] <> [ActualCount];

/* --- 2. All 486 columns (ordinal, type, length, precision, scale, nullability) --- */
DECLARE @ExpCols TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [Ord] INT, [Col] SYSNAME, [Typ] SYSNAME, [MLen] INT, [Prec] INT, [Scale] INT, [IsNull] BIT);
INSERT INTO @ExpCols VALUES
    (N'dw', N'DimDate', 1, N'DateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'DimDate', 2, N'FullDate', N'date', 3, 10, 0, 0),
    (N'dw', N'DimDate', 3, N'CalendarYear', N'smallint', 2, 5, 0, 0),
    (N'dw', N'DimDate', 4, N'QuarterNumber', N'tinyint', 1, 3, 0, 0),
    (N'dw', N'DimDate', 5, N'QuarterName', N'varchar', 10, 0, 0, 0),
    (N'dw', N'DimDate', 6, N'MonthNumber', N'tinyint', 1, 3, 0, 0),
    (N'dw', N'DimDate', 7, N'MonthName', N'varchar', 15, 0, 0, 0),
    (N'dw', N'DimDate', 8, N'MonthShortName', N'char', 3, 0, 0, 0),
    (N'dw', N'DimDate', 9, N'YearMonth', N'char', 7, 0, 0, 0),
    (N'dw', N'DimDate', 10, N'DayOfMonth', N'tinyint', 1, 3, 0, 0),
    (N'dw', N'DimDate', 11, N'DayOfYear', N'smallint', 2, 5, 0, 0),
    (N'dw', N'DimDate', 12, N'DayOfWeekNum', N'tinyint', 1, 3, 0, 0),
    (N'dw', N'DimDate', 13, N'DayName', N'varchar', 15, 0, 0, 0),
    (N'dw', N'DimDate', 14, N'WeekOfYear', N'tinyint', 1, 3, 0, 0),
    (N'dw', N'DimDate', 15, N'IsWeekend', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimDate', 16, N'IsMonthEnd', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimDate', 17, N'IsQuarterEnd', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimDate', 18, N'IsYearEnd', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimDate', 19, N'IsSentinel', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimDistributionCentre', 1, N'DistributionCentreKey', N'int', 4, 10, 0, 0),
    (N'dw', N'DimDistributionCentre', 2, N'CentreCode', N'varchar', 20, 0, 0, 0),
    (N'dw', N'DimDistributionCentre', 3, N'CentreName', N'varchar', 150, 0, 0, 0),
    (N'dw', N'DimDistributionCentre', 4, N'City', N'varchar', 100, 0, 0, 0),
    (N'dw', N'DimDistributionCentre', 5, N'Province', N'varchar', 100, 0, 0, 0),
    (N'dw', N'DimDistributionCentre', 6, N'Country', N'varchar', 100, 0, 0, 0),
    (N'dw', N'DimDistributionCentre', 7, N'IsActive', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimDistributionCentre', 8, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'dw', N'DimDistributionCentre', 9, N'IsInferred', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimDistributionCentre', 10, N'SourceCreatedAt', N'datetime2', 6, 19, 0, 1),
    (N'dw', N'DimDistributionCentre', 11, N'LastSeenBatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'DimDistributionCentre', 12, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimDistributionCentre', 13, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimSupplier', 1, N'SupplierKey', N'int', 4, 10, 0, 0),
    (N'dw', N'DimSupplier', 2, N'SupplierCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'DimSupplier', 3, N'SupplierName', N'varchar', 200, 0, 0, 0),
    (N'dw', N'DimSupplier', 4, N'ContactEmail', N'varchar', 255, 0, 0, 1),
    (N'dw', N'DimSupplier', 5, N'Phone', N'varchar', 30, 0, 0, 1),
    (N'dw', N'DimSupplier', 6, N'Country', N'varchar', 100, 0, 0, 0),
    (N'dw', N'DimSupplier', 7, N'IsActive', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimSupplier', 8, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'dw', N'DimSupplier', 9, N'IsInferred', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimSupplier', 10, N'SourceCreatedAt', N'datetime2', 6, 19, 0, 1),
    (N'dw', N'DimSupplier', 11, N'LastSeenBatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'DimSupplier', 12, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimSupplier', 13, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimProduct', 1, N'ProductKey', N'int', 4, 10, 0, 0),
    (N'dw', N'DimProduct', 2, N'ProductCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'DimProduct', 3, N'ProductName', N'varchar', 200, 0, 0, 0),
    (N'dw', N'DimProduct', 4, N'CategoryCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'DimProduct', 5, N'CategoryName', N'varchar', 100, 0, 0, 0),
    (N'dw', N'DimProduct', 6, N'ParentCategoryCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'DimProduct', 7, N'ParentCategoryName', N'varchar', 100, 0, 0, 0),
    (N'dw', N'DimProduct', 8, N'PrimarySupplierCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'DimProduct', 9, N'PrimarySupplierName', N'varchar', 200, 0, 0, 0),
    (N'dw', N'DimProduct', 10, N'UnitOfMeasure', N'varchar', 20, 0, 0, 0),
    (N'dw', N'DimProduct', 11, N'UnitCost', N'decimal', 9, 19, 4, 0),
    (N'dw', N'DimProduct', 12, N'UnitPrice', N'decimal', 9, 19, 4, 0),
    (N'dw', N'DimProduct', 13, N'IsPerishable', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimProduct', 14, N'IsActive', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimProduct', 15, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'dw', N'DimProduct', 16, N'EffectiveFromUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimProduct', 17, N'EffectiveToUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimProduct', 18, N'IsCurrent', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimProduct', 19, N'IsInferred', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimProduct', 20, N'SourceCreatedAt', N'datetime2', 6, 19, 0, 1),
    (N'dw', N'DimProduct', 21, N'LastSeenBatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'DimProduct', 22, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimProduct', 23, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimCustomer', 1, N'CustomerKey', N'bigint', 8, 19, 0, 0),
    (N'dw', N'DimCustomer', 2, N'CustomerCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'DimCustomer', 3, N'CustomerName', N'varchar', 200, 0, 0, 0),
    (N'dw', N'DimCustomer', 4, N'Email', N'varchar', 255, 0, 0, 1),
    (N'dw', N'DimCustomer', 5, N'Phone', N'varchar', 30, 0, 0, 1),
    (N'dw', N'DimCustomer', 6, N'CustomerType', N'varchar', 30, 0, 0, 0),
    (N'dw', N'DimCustomer', 7, N'City', N'varchar', 100, 0, 0, 0),
    (N'dw', N'DimCustomer', 8, N'Province', N'varchar', 100, 0, 0, 0),
    (N'dw', N'DimCustomer', 9, N'HomeCentreCode', N'varchar', 20, 0, 0, 0),
    (N'dw', N'DimCustomer', 10, N'HomeCentreName', N'varchar', 150, 0, 0, 0),
    (N'dw', N'DimCustomer', 11, N'IsActive', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimCustomer', 12, N'RowHashScd1', N'binary', 32, 0, 0, 0),
    (N'dw', N'DimCustomer', 13, N'RowHashScd2', N'binary', 32, 0, 0, 0),
    (N'dw', N'DimCustomer', 14, N'EffectiveFromUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimCustomer', 15, N'EffectiveToUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimCustomer', 16, N'IsCurrent', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimCustomer', 17, N'IsInferred', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimCustomer', 18, N'SourceCreatedAt', N'datetime2', 6, 19, 0, 1),
    (N'dw', N'DimCustomer', 19, N'LastSeenBatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'DimCustomer', 20, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimCustomer', 21, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimCarrier', 1, N'CarrierKey', N'int', 4, 10, 0, 0),
    (N'dw', N'DimCarrier', 2, N'CarrierCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'DimCarrier', 3, N'CarrierName', N'varchar', 150, 0, 0, 0),
    (N'dw', N'DimCarrier', 4, N'CarrierType', N'varchar', 25, 0, 0, 0),
    (N'dw', N'DimCarrier', 5, N'IsActive', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimCarrier', 6, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'dw', N'DimCarrier', 7, N'IsInferred', N'bit', 1, 1, 0, 0),
    (N'dw', N'DimCarrier', 8, N'SourceModifiedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'dw', N'DimCarrier', 9, N'LastSeenBatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'DimCarrier', 10, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'DimCarrier', 11, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactSales', 1, N'SalesFactID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactSales', 2, N'OrderDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactSales', 3, N'RequiredDeliveryDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactSales', 4, N'CustomerKey', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactSales', 5, N'ProductKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactSales', 6, N'DistributionCentreKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactSales', 7, N'SourceSystemCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'FactSales', 8, N'SalesOrderID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactSales', 9, N'SalesOrderLineID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactSales', 10, N'OrderNumber', N'varchar', 40, 0, 0, 0),
    (N'dw', N'FactSales', 11, N'SourceOrderID', N'varchar', 50, 0, 0, 0),
    (N'dw', N'FactSales', 12, N'SourceOrderLineID', N'varchar', 60, 0, 0, 0),
    (N'dw', N'FactSales', 13, N'LineNumber', N'int', 4, 10, 0, 0),
    (N'dw', N'FactSales', 14, N'OrderStatus', N'varchar', 20, 0, 0, 0),
    (N'dw', N'FactSales', 15, N'CurrencyCode', N'char', 3, 0, 0, 0),
    (N'dw', N'FactSales', 16, N'IsOrderDeleted', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactSales', 17, N'IsLineDeleted', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactSales', 18, N'OrderedQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactSales', 19, N'UnitPrice', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactSales', 20, N'DiscountRate', N'decimal', 5, 5, 4, 0),
    (N'dw', N'FactSales', 21, N'DiscountAmount', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactSales', 22, N'GrossLineAmount', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactSales', 23, N'NetLineTotal', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactSales', 24, N'AllocatedTaxAmount', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactSales', 25, N'LineTotalWithTax', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactSales', 26, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'dw', N'FactSales', 27, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactSales', 28, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactSales', 29, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactPurchase', 1, N'PurchaseFactID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchase', 2, N'OrderDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchase', 3, N'ExpectedDeliveryDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchase', 4, N'SupplierKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchase', 5, N'ProductKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchase', 6, N'DistributionCentreKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchase', 7, N'SourceSystemCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'FactPurchase', 8, N'PurchaseOrderID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchase', 9, N'PurchaseOrderLineID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchase', 10, N'PurchaseOrderNumber', N'varchar', 40, 0, 0, 0),
    (N'dw', N'FactPurchase', 11, N'SourcePurchaseOrderID', N'varchar', 50, 0, 0, 0),
    (N'dw', N'FactPurchase', 12, N'SourcePurchaseOrderLineID', N'varchar', 60, 0, 0, 0),
    (N'dw', N'FactPurchase', 13, N'LineNumber', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchase', 14, N'OrderStatus', N'varchar', 25, 0, 0, 0),
    (N'dw', N'FactPurchase', 15, N'CurrencyCode', N'char', 3, 0, 0, 0),
    (N'dw', N'FactPurchase', 16, N'IsOrderDeleted', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactPurchase', 17, N'IsLineDeleted', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactPurchase', 18, N'OrderedQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactPurchase', 19, N'UnitCost', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactPurchase', 20, N'DiscountRate', N'decimal', 5, 5, 4, 0),
    (N'dw', N'FactPurchase', 21, N'DiscountAmount', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactPurchase', 22, N'GrossLineAmount', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactPurchase', 23, N'NetLineTotal', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactPurchase', 24, N'AllocatedTaxAmount', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactPurchase', 25, N'LineTotalWithTax', N'decimal', 9, 19, 4, 0),
    (N'dw', N'FactPurchase', 26, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'dw', N'FactPurchase', 27, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchase', 28, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactPurchase', 29, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactPurchaseReceipt', 1, N'PurchaseReceiptFactID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 2, N'ReceiptDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 3, N'OrderDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 4, N'ExpectedDeliveryDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 5, N'ExpiryDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 6, N'SupplierKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 7, N'ProductKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 8, N'DistributionCentreKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 9, N'SourceSystemCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 10, N'PurchaseReceiptID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 11, N'PurchaseReceiptLineID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 12, N'PurchaseOrderID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 13, N'PurchaseOrderLineID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 14, N'ReceiptNumber', N'varchar', 40, 0, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 15, N'PurchaseOrderNumber', N'varchar', 40, 0, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 16, N'SourceReceiptLineID', N'varchar', 60, 0, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 17, N'LineNumber', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 18, N'LotNumber', N'varchar', 50, 0, 0, 1),
    (N'dw', N'FactPurchaseReceipt', 19, N'ReceiptStatus', N'varchar', 20, 0, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 20, N'SupplierDeliveryNote', N'varchar', 60, 0, 0, 1),
    (N'dw', N'FactPurchaseReceipt', 21, N'RejectionReason', N'varchar', 200, 0, 0, 1),
    (N'dw', N'FactPurchaseReceipt', 22, N'IsReceiptDeleted', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 23, N'IsLineDeleted', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 24, N'IsOrderDeleted', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 25, N'ReceivedQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactPurchaseReceipt', 26, N'AcceptedQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactPurchaseReceipt', 27, N'RejectedQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactPurchaseReceipt', 28, N'DeliveryVarianceDays', N'int', 4, 10, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 29, N'IsOnTime', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 30, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 31, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactPurchaseReceipt', 32, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactPurchaseReceipt', 33, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactInventoryTransaction', 1, N'InventoryTxnFactID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactInventoryTransaction', 2, N'OccurredDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactInventoryTransaction', 3, N'PostedDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactInventoryTransaction', 4, N'ExpiryDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactInventoryTransaction', 5, N'ProductKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactInventoryTransaction', 6, N'DistributionCentreKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactInventoryTransaction', 7, N'InventoryTransactionID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactInventoryTransaction', 8, N'InventoryLotID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactInventoryTransaction', 9, N'PostingReference', N'varchar', 120, 0, 0, 0),
    (N'dw', N'FactInventoryTransaction', 10, N'LotNumber', N'varchar', 80, 0, 0, 0),
    (N'dw', N'FactInventoryTransaction', 11, N'IsSystemGeneratedLot', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactInventoryTransaction', 12, N'MovementType', N'varchar', 30, 0, 0, 0),
    (N'dw', N'FactInventoryTransaction', 13, N'SourceDocumentType', N'varchar', 30, 0, 0, 0),
    (N'dw', N'FactInventoryTransaction', 14, N'SourceDocumentID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactInventoryTransaction', 15, N'SourceDocumentLineID', N'bigint', 8, 19, 0, 1),
    (N'dw', N'FactInventoryTransaction', 16, N'OccurredAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactInventoryTransaction', 17, N'PostedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactInventoryTransaction', 18, N'CreatedBy', N'nvarchar', 256, 0, 0, 0),
    (N'dw', N'FactInventoryTransaction', 19, N'Notes', N'nvarchar', 1000, 0, 0, 1),
    (N'dw', N'FactInventoryTransaction', 20, N'QuantityChange', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactInventoryTransaction', 21, N'AbsoluteQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactInventoryTransaction', 22, N'InboundQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactInventoryTransaction', 23, N'OutboundQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactInventoryTransaction', 24, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactInventoryTransaction', 25, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactDelivery', 1, N'DeliveryFactID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactDelivery', 2, N'PlannedDeliveryDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactDelivery', 3, N'DispatchedDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactDelivery', 4, N'DeliveredDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactDelivery', 5, N'OrderDateKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactDelivery', 6, N'CustomerKey', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactDelivery', 7, N'ProductKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactDelivery', 8, N'DistributionCentreKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactDelivery', 9, N'CarrierKey', N'int', 4, 10, 0, 0),
    (N'dw', N'FactDelivery', 10, N'SourceSystemCode', N'varchar', 30, 0, 0, 0),
    (N'dw', N'FactDelivery', 11, N'DeliveryID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactDelivery', 12, N'DeliveryLineID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactDelivery', 13, N'DeliveryNumber', N'varchar', 40, 0, 0, 0),
    (N'dw', N'FactDelivery', 14, N'SalesOrderID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactDelivery', 15, N'SalesOrderLineID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactDelivery', 16, N'OrderNumber', N'varchar', 40, 0, 0, 0),
    (N'dw', N'FactDelivery', 17, N'SourceDeliveryLineID', N'varchar', 60, 0, 0, 0),
    (N'dw', N'FactDelivery', 18, N'LineNumber', N'int', 4, 10, 0, 0),
    (N'dw', N'FactDelivery', 19, N'RouteCode', N'varchar', 30, 0, 0, 1),
    (N'dw', N'FactDelivery', 20, N'StopSequence', N'int', 4, 10, 0, 1),
    (N'dw', N'FactDelivery', 21, N'VehicleCode', N'varchar', 30, 0, 0, 1),
    (N'dw', N'FactDelivery', 22, N'LotNumber', N'varchar', 80, 0, 0, 1),
    (N'dw', N'FactDelivery', 23, N'DeliveryStatus', N'varchar', 25, 0, 0, 0),
    (N'dw', N'FactDelivery', 24, N'ProofOfDeliveryRef', N'varchar', 120, 0, 0, 1),
    (N'dw', N'FactDelivery', 25, N'ReceivedByName', N'varchar', 120, 0, 0, 1),
    (N'dw', N'FactDelivery', 26, N'FailureReason', N'varchar', 200, 0, 0, 1),
    (N'dw', N'FactDelivery', 27, N'LineExceptionReason', N'varchar', 200, 0, 0, 1),
    (N'dw', N'FactDelivery', 28, N'DispatchedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'dw', N'FactDelivery', 29, N'DeliveredAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'dw', N'FactDelivery', 30, N'IsDeliveryDeleted', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactDelivery', 31, N'IsLineDeleted', N'bit', 1, 1, 0, 0),
    (N'dw', N'FactDelivery', 32, N'PlannedQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactDelivery', 33, N'DispatchedQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactDelivery', 34, N'DeliveredQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactDelivery', 35, N'ReturnedQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactDelivery', 36, N'ShortQuantity', N'decimal', 9, 18, 3, 0),
    (N'dw', N'FactDelivery', 37, N'DispatchToDeliveryHours', N'decimal', 9, 10, 2, 1),
    (N'dw', N'FactDelivery', 38, N'IsDeliveredOnTime', N'bit', 1, 1, 0, 1),
    (N'dw', N'FactDelivery', 39, N'IsInFull', N'bit', 1, 1, 0, 1),
    (N'dw', N'FactDelivery', 40, N'IsOTIF', N'bit', 1, 1, 0, 1),
    (N'dw', N'FactDelivery', 41, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'dw', N'FactDelivery', 42, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'dw', N'FactDelivery', 43, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'dw', N'FactDelivery', 44, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'DistributionCentre', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'DistributionCentre', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'DistributionCentre', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'DistributionCentre', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'DistributionCentre', 5, N'SourceCentreID', N'int', 4, 10, 0, 1),
    (N'stg', N'DistributionCentre', 6, N'CentreCode', N'varchar', 20, 0, 0, 1),
    (N'stg', N'DistributionCentre', 7, N'CentreName', N'varchar', 150, 0, 0, 1),
    (N'stg', N'DistributionCentre', 8, N'City', N'varchar', 100, 0, 0, 1),
    (N'stg', N'DistributionCentre', 9, N'Province', N'varchar', 100, 0, 0, 1),
    (N'stg', N'DistributionCentre', 10, N'Country', N'varchar', 100, 0, 0, 1),
    (N'stg', N'DistributionCentre', 11, N'IsActive', N'bit', 1, 1, 0, 1),
    (N'stg', N'DistributionCentre', 12, N'SourceCreatedAt', N'datetime2', 6, 19, 0, 1),
    (N'stg', N'DistributionCentre', 13, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'stg', N'Supplier', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'Supplier', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'Supplier', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'Supplier', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'Supplier', 5, N'SourceSupplierID', N'int', 4, 10, 0, 1),
    (N'stg', N'Supplier', 6, N'SupplierCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Supplier', 7, N'SupplierName', N'varchar', 200, 0, 0, 1),
    (N'stg', N'Supplier', 8, N'ContactEmail', N'varchar', 255, 0, 0, 1),
    (N'stg', N'Supplier', 9, N'Phone', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Supplier', 10, N'Country', N'varchar', 100, 0, 0, 1),
    (N'stg', N'Supplier', 11, N'IsActive', N'bit', 1, 1, 0, 1),
    (N'stg', N'Supplier', 12, N'SourceCreatedAt', N'datetime2', 6, 19, 0, 1),
    (N'stg', N'Supplier', 13, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'stg', N'Product', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'Product', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'Product', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'Product', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'Product', 5, N'SourceProductID', N'int', 4, 10, 0, 1),
    (N'stg', N'Product', 6, N'ProductCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Product', 7, N'ProductName', N'varchar', 200, 0, 0, 1),
    (N'stg', N'Product', 8, N'CategoryCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Product', 9, N'CategoryName', N'varchar', 100, 0, 0, 1),
    (N'stg', N'Product', 10, N'ParentCategoryCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Product', 11, N'ParentCategoryName', N'varchar', 100, 0, 0, 1),
    (N'stg', N'Product', 12, N'PrimarySupplierCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Product', 13, N'PrimarySupplierName', N'varchar', 200, 0, 0, 1),
    (N'stg', N'Product', 14, N'UnitOfMeasure', N'varchar', 20, 0, 0, 1),
    (N'stg', N'Product', 15, N'UnitCost', N'decimal', 9, 19, 4, 1),
    (N'stg', N'Product', 16, N'UnitPrice', N'decimal', 9, 19, 4, 1),
    (N'stg', N'Product', 17, N'IsPerishable', N'bit', 1, 1, 0, 1),
    (N'stg', N'Product', 18, N'IsActive', N'bit', 1, 1, 0, 1),
    (N'stg', N'Product', 19, N'SourceCreatedAt', N'datetime2', 6, 19, 0, 1),
    (N'stg', N'Product', 20, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'stg', N'Customer', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'Customer', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'Customer', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'Customer', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'Customer', 5, N'SourceCustomerID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'Customer', 6, N'CustomerCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Customer', 7, N'CustomerName', N'varchar', 200, 0, 0, 1),
    (N'stg', N'Customer', 8, N'Email', N'varchar', 255, 0, 0, 1),
    (N'stg', N'Customer', 9, N'Phone', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Customer', 10, N'CustomerType', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Customer', 11, N'City', N'varchar', 100, 0, 0, 1),
    (N'stg', N'Customer', 12, N'Province', N'varchar', 100, 0, 0, 1),
    (N'stg', N'Customer', 13, N'HomeCentreCode', N'varchar', 20, 0, 0, 1),
    (N'stg', N'Customer', 14, N'HomeCentreName', N'varchar', 150, 0, 0, 1),
    (N'stg', N'Customer', 15, N'IsActive', N'bit', 1, 1, 0, 1),
    (N'stg', N'Customer', 16, N'SourceCreatedAt', N'datetime2', 6, 19, 0, 1),
    (N'stg', N'Customer', 17, N'RowHashScd1', N'binary', 32, 0, 0, 0),
    (N'stg', N'Customer', 18, N'RowHashScd2', N'binary', 32, 0, 0, 0),
    (N'stg', N'Carrier', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'Carrier', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'Carrier', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'Carrier', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'Carrier', 5, N'SourceCarrierID', N'int', 4, 10, 0, 1),
    (N'stg', N'Carrier', 6, N'CarrierCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'Carrier', 7, N'CarrierName', N'varchar', 150, 0, 0, 1),
    (N'stg', N'Carrier', 8, N'CarrierType', N'varchar', 25, 0, 0, 1),
    (N'stg', N'Carrier', 9, N'IsActive', N'bit', 1, 1, 0, 1),
    (N'stg', N'Carrier', 10, N'SourceModifiedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'stg', N'Carrier', 11, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'stg', N'SalesOrderLine', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'SalesOrderLine', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'SalesOrderLine', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'SalesOrderLine', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'SalesOrderLine', 5, N'SourceSystemCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'SalesOrderLine', 6, N'SalesOrderID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'SalesOrderLine', 7, N'SalesOrderLineID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'SalesOrderLine', 8, N'OrderNumber', N'varchar', 40, 0, 0, 1),
    (N'stg', N'SalesOrderLine', 9, N'SourceOrderID', N'varchar', 50, 0, 0, 1),
    (N'stg', N'SalesOrderLine', 10, N'SourceOrderLineID', N'varchar', 60, 0, 0, 1),
    (N'stg', N'SalesOrderLine', 11, N'LineNumber', N'int', 4, 10, 0, 1),
    (N'stg', N'SalesOrderLine', 12, N'CustomerCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'SalesOrderLine', 13, N'ProductCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'SalesOrderLine', 14, N'OrderCentreCode', N'varchar', 20, 0, 0, 1),
    (N'stg', N'SalesOrderLine', 15, N'OrderDate', N'date', 3, 10, 0, 1),
    (N'stg', N'SalesOrderLine', 16, N'RequiredDeliveryDate', N'date', 3, 10, 0, 1),
    (N'stg', N'SalesOrderLine', 17, N'OrderStatus', N'varchar', 20, 0, 0, 1),
    (N'stg', N'SalesOrderLine', 18, N'CurrencyCode', N'char', 3, 0, 0, 1),
    (N'stg', N'SalesOrderLine', 19, N'OrderedQuantity', N'decimal', 9, 18, 3, 1),
    (N'stg', N'SalesOrderLine', 20, N'UnitPrice', N'decimal', 9, 19, 4, 1),
    (N'stg', N'SalesOrderLine', 21, N'DiscountRate', N'decimal', 5, 5, 4, 1),
    (N'stg', N'SalesOrderLine', 22, N'DiscountAmount', N'decimal', 9, 19, 4, 1),
    (N'stg', N'SalesOrderLine', 23, N'GrossLineAmount', N'decimal', 9, 19, 4, 1),
    (N'stg', N'SalesOrderLine', 24, N'NetLineTotal', N'decimal', 9, 19, 4, 1),
    (N'stg', N'SalesOrderLine', 25, N'HeaderTaxTotalAmount', N'decimal', 9, 19, 4, 1),
    (N'stg', N'SalesOrderLine', 26, N'HeaderOrderTotalAmount', N'decimal', 9, 19, 4, 1),
    (N'stg', N'SalesOrderLine', 27, N'IsOrderDeleted', N'bit', 1, 1, 0, 1),
    (N'stg', N'SalesOrderLine', 28, N'IsLineDeleted', N'bit', 1, 1, 0, 1),
    (N'stg', N'SalesOrderLine', 29, N'SourceModifiedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'stg', N'SalesOrderLine', 30, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'stg', N'PurchaseOrderLine', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'PurchaseOrderLine', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'PurchaseOrderLine', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'PurchaseOrderLine', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'PurchaseOrderLine', 5, N'SourceSystemCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'PurchaseOrderLine', 6, N'PurchaseOrderID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'PurchaseOrderLine', 7, N'PurchaseOrderLineID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'PurchaseOrderLine', 8, N'PurchaseOrderNumber', N'varchar', 40, 0, 0, 1),
    (N'stg', N'PurchaseOrderLine', 9, N'SourcePurchaseOrderID', N'varchar', 50, 0, 0, 1),
    (N'stg', N'PurchaseOrderLine', 10, N'SourcePurchaseOrderLineID', N'varchar', 60, 0, 0, 1),
    (N'stg', N'PurchaseOrderLine', 11, N'LineNumber', N'int', 4, 10, 0, 1),
    (N'stg', N'PurchaseOrderLine', 12, N'SupplierCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'PurchaseOrderLine', 13, N'ProductCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'PurchaseOrderLine', 14, N'OrderCentreCode', N'varchar', 20, 0, 0, 1),
    (N'stg', N'PurchaseOrderLine', 15, N'OrderDate', N'date', 3, 10, 0, 1),
    (N'stg', N'PurchaseOrderLine', 16, N'ExpectedDeliveryDate', N'date', 3, 10, 0, 1),
    (N'stg', N'PurchaseOrderLine', 17, N'OrderStatus', N'varchar', 25, 0, 0, 1),
    (N'stg', N'PurchaseOrderLine', 18, N'CurrencyCode', N'char', 3, 0, 0, 1),
    (N'stg', N'PurchaseOrderLine', 19, N'OrderedQuantity', N'decimal', 9, 18, 3, 1),
    (N'stg', N'PurchaseOrderLine', 20, N'UnitCost', N'decimal', 9, 19, 4, 1),
    (N'stg', N'PurchaseOrderLine', 21, N'DiscountRate', N'decimal', 5, 5, 4, 1),
    (N'stg', N'PurchaseOrderLine', 22, N'DiscountAmount', N'decimal', 9, 19, 4, 1),
    (N'stg', N'PurchaseOrderLine', 23, N'GrossLineAmount', N'decimal', 9, 19, 4, 1),
    (N'stg', N'PurchaseOrderLine', 24, N'NetLineTotal', N'decimal', 9, 19, 4, 1),
    (N'stg', N'PurchaseOrderLine', 25, N'HeaderTaxTotalAmount', N'decimal', 9, 19, 4, 1),
    (N'stg', N'PurchaseOrderLine', 26, N'HeaderOrderTotalAmount', N'decimal', 9, 19, 4, 1),
    (N'stg', N'PurchaseOrderLine', 27, N'IsOrderDeleted', N'bit', 1, 1, 0, 1),
    (N'stg', N'PurchaseOrderLine', 28, N'IsLineDeleted', N'bit', 1, 1, 0, 1),
    (N'stg', N'PurchaseOrderLine', 29, N'SourceModifiedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'stg', N'PurchaseOrderLine', 30, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'stg', N'PurchaseReceiptLine', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'PurchaseReceiptLine', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'PurchaseReceiptLine', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'PurchaseReceiptLine', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'PurchaseReceiptLine', 5, N'SourceSystemCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 6, N'PurchaseReceiptID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 7, N'PurchaseReceiptLineID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 8, N'PurchaseOrderID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 9, N'PurchaseOrderLineID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 10, N'ReceiptNumber', N'varchar', 40, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 11, N'PurchaseOrderNumber', N'varchar', 40, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 12, N'SourceReceiptLineID', N'varchar', 60, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 13, N'LineNumber', N'int', 4, 10, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 14, N'SupplierCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 15, N'ProductCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 16, N'OrderCentreCode', N'varchar', 20, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 17, N'OrderDate', N'date', 3, 10, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 18, N'ExpectedDeliveryDate', N'date', 3, 10, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 19, N'ReceiptDate', N'date', 3, 10, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 20, N'ExpiryDate', N'date', 3, 10, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 21, N'LotNumber', N'varchar', 50, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 22, N'ReceiptStatus', N'varchar', 20, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 23, N'SupplierDeliveryNote', N'varchar', 60, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 24, N'ReceivedQuantity', N'decimal', 9, 18, 3, 1),
    (N'stg', N'PurchaseReceiptLine', 25, N'AcceptedQuantity', N'decimal', 9, 18, 3, 1),
    (N'stg', N'PurchaseReceiptLine', 26, N'RejectedQuantity', N'decimal', 9, 18, 3, 1),
    (N'stg', N'PurchaseReceiptLine', 27, N'RejectionReason', N'varchar', 200, 0, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 28, N'IsReceiptDeleted', N'bit', 1, 1, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 29, N'IsLineDeleted', N'bit', 1, 1, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 30, N'IsOrderDeleted', N'bit', 1, 1, 0, 1),
    (N'stg', N'PurchaseReceiptLine', 31, N'SourceModifiedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'stg', N'PurchaseReceiptLine', 32, N'RowHash', N'binary', 32, 0, 0, 0),
    (N'stg', N'InventoryTransaction', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'InventoryTransaction', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'InventoryTransaction', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'InventoryTransaction', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'InventoryTransaction', 5, N'InventoryTransactionID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'InventoryTransaction', 6, N'InventoryLotID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'InventoryTransaction', 7, N'ProductCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'InventoryTransaction', 8, N'CentreCode', N'varchar', 20, 0, 0, 1),
    (N'stg', N'InventoryTransaction', 9, N'LotNumber', N'varchar', 80, 0, 0, 1),
    (N'stg', N'InventoryTransaction', 10, N'ExpiryDate', N'date', 3, 10, 0, 1),
    (N'stg', N'InventoryTransaction', 11, N'IsSystemGeneratedLot', N'bit', 1, 1, 0, 1),
    (N'stg', N'InventoryTransaction', 12, N'MovementType', N'varchar', 30, 0, 0, 1),
    (N'stg', N'InventoryTransaction', 13, N'QuantityChange', N'decimal', 9, 18, 3, 1),
    (N'stg', N'InventoryTransaction', 14, N'SourceDocumentType', N'varchar', 30, 0, 0, 1),
    (N'stg', N'InventoryTransaction', 15, N'SourceDocumentID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'InventoryTransaction', 16, N'SourceDocumentLineID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'InventoryTransaction', 17, N'PostingReference', N'varchar', 120, 0, 0, 1),
    (N'stg', N'InventoryTransaction', 18, N'OccurredAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'stg', N'InventoryTransaction', 19, N'PostedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'stg', N'InventoryTransaction', 20, N'CreatedBy', N'nvarchar', 256, 0, 0, 1),
    (N'stg', N'InventoryTransaction', 21, N'Notes', N'nvarchar', 1000, 0, 0, 1),
    (N'stg', N'DeliveryLine', 1, N'StagingID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'DeliveryLine', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'stg', N'DeliveryLine', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'stg', N'DeliveryLine', 4, N'ExtractedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'stg', N'DeliveryLine', 5, N'SourceSystemCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'DeliveryLine', 6, N'DeliveryID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'DeliveryLine', 7, N'DeliveryLineID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'DeliveryLine', 8, N'DeliveryNumber', N'varchar', 40, 0, 0, 1),
    (N'stg', N'DeliveryLine', 9, N'SalesOrderID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'DeliveryLine', 10, N'SalesOrderLineID', N'bigint', 8, 19, 0, 1),
    (N'stg', N'DeliveryLine', 11, N'OrderNumber', N'varchar', 40, 0, 0, 1),
    (N'stg', N'DeliveryLine', 12, N'SourceDeliveryLineID', N'varchar', 60, 0, 0, 1),
    (N'stg', N'DeliveryLine', 13, N'LineNumber', N'int', 4, 10, 0, 1),
    (N'stg', N'DeliveryLine', 14, N'CustomerCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'DeliveryLine', 15, N'ProductCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'DeliveryLine', 16, N'FulfillingCentreCode', N'varchar', 20, 0, 0, 1),
    (N'stg', N'DeliveryLine', 17, N'CarrierCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'DeliveryLine', 18, N'VehicleCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'DeliveryLine', 19, N'LotNumber', N'varchar', 80, 0, 0, 1),
    (N'stg', N'DeliveryLine', 20, N'RouteCode', N'varchar', 30, 0, 0, 1),
    (N'stg', N'DeliveryLine', 21, N'StopSequence', N'int', 4, 10, 0, 1),
    (N'stg', N'DeliveryLine', 22, N'OrderDate', N'date', 3, 10, 0, 1),
    (N'stg', N'DeliveryLine', 23, N'PlannedDeliveryDate', N'date', 3, 10, 0, 1),
    (N'stg', N'DeliveryLine', 24, N'DispatchedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'stg', N'DeliveryLine', 25, N'DeliveredAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'stg', N'DeliveryLine', 26, N'DeliveryStatus', N'varchar', 25, 0, 0, 1),
    (N'stg', N'DeliveryLine', 27, N'ProofOfDeliveryRef', N'varchar', 120, 0, 0, 1),
    (N'stg', N'DeliveryLine', 28, N'ReceivedByName', N'varchar', 120, 0, 0, 1),
    (N'stg', N'DeliveryLine', 29, N'FailureReason', N'varchar', 200, 0, 0, 1),
    (N'stg', N'DeliveryLine', 30, N'LineExceptionReason', N'varchar', 200, 0, 0, 1),
    (N'stg', N'DeliveryLine', 31, N'PlannedQuantity', N'decimal', 9, 18, 3, 1),
    (N'stg', N'DeliveryLine', 32, N'DispatchedQuantity', N'decimal', 9, 18, 3, 1),
    (N'stg', N'DeliveryLine', 33, N'DeliveredQuantity', N'decimal', 9, 18, 3, 1),
    (N'stg', N'DeliveryLine', 34, N'ReturnedQuantity', N'decimal', 9, 18, 3, 1),
    (N'stg', N'DeliveryLine', 35, N'IsDeliveryDeleted', N'bit', 1, 1, 0, 1),
    (N'stg', N'DeliveryLine', 36, N'IsLineDeleted', N'bit', 1, 1, 0, 1),
    (N'stg', N'DeliveryLine', 37, N'SourceModifiedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'stg', N'DeliveryLine', 38, N'RowHash', N'binary', 32, 0, 0, 0);

DECLARE @ActCols TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [Ord] INT, [Col] SYSNAME, [Typ] SYSNAME, [MLen] INT, [Prec] INT, [Scale] INT, [IsNull] BIT);
INSERT INTO @ActCols
SELECT s.name COLLATE DATABASE_DEFAULT, t.name COLLATE DATABASE_DEFAULT, c.column_id,
       c.name COLLATE DATABASE_DEFAULT, ty.name COLLATE DATABASE_DEFAULT,
       c.max_length, c.precision, c.scale, c.is_nullable
FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id
JOIN sys.schemas s ON s.schema_id = t.schema_id JOIN sys.types ty ON ty.user_type_id = c.user_type_id
WHERE s.name IN (N'stg', N'dw');

SELECT N'COLUMN_DRIFT' AS [DriftType], COALESCE(e.[Sch], a.[Sch]) AS [Sch], COALESCE(e.[Tbl], a.[Tbl]) AS [Tbl],
       COALESCE(e.[Col], a.[Col]) AS [Col], e.[Typ] AS [ExpTyp], a.[Typ] AS [ActTyp], e.[MLen] AS [ExpLen], a.[MLen] AS [ActLen],
       e.[Prec] AS [ExpPrec], a.[Prec] AS [ActPrec], e.[Scale] AS [ExpScale], a.[Scale] AS [ActScale], e.[IsNull] AS [ExpNull], a.[IsNull] AS [ActNull]
FROM @ExpCols e FULL OUTER JOIN @ActCols a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[Col] = e.[Col]
WHERE e.[Col] IS NULL OR a.[Col] IS NULL OR e.[Ord] <> a.[Ord] OR e.[Typ] <> a.[Typ]
   OR e.[MLen] <> a.[MLen] OR e.[Prec] <> a.[Prec] OR e.[Scale] <> a.[Scale] OR e.[IsNull] <> a.[IsNull];
SELECT @Issues += (
    SELECT COUNT(*) FROM @ExpCols e FULL OUTER JOIN @ActCols a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[Col] = e.[Col]
    WHERE e.[Col] IS NULL OR a.[Col] IS NULL OR e.[Ord] <> a.[Ord] OR e.[Typ] <> a.[Typ]
       OR e.[MLen] <> a.[MLen] OR e.[Prec] <> a.[Prec] OR e.[Scale] <> a.[Scale] OR e.[IsNull] <> a.[IsNull]
);

/* --- 3. PK & UQ ordered key columns --- */
DECLARE @ExpKeys TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [KType] VARCHAR(4), [KName] SYSNAME, [KCols] NVARCHAR(400));
INSERT INTO @ExpKeys VALUES
    (N'dw', N'DimDate', 'PK', N'PK_DimDate', N'DateKey ASC'),
    (N'dw', N'DimDistributionCentre', 'PK', N'PK_DimDistributionCentre', N'DistributionCentreKey ASC'),
    (N'dw', N'DimSupplier', 'PK', N'PK_DimSupplier', N'SupplierKey ASC'),
    (N'dw', N'DimProduct', 'PK', N'PK_DimProduct', N'ProductKey ASC'),
    (N'dw', N'DimCustomer', 'PK', N'PK_DimCustomer', N'CustomerKey ASC'),
    (N'dw', N'DimCarrier', 'PK', N'PK_DimCarrier', N'CarrierKey ASC'),
    (N'dw', N'FactSales', 'PK', N'PK_FactSales', N'SalesFactID ASC'),
    (N'dw', N'FactPurchase', 'PK', N'PK_FactPurchase', N'PurchaseFactID ASC'),
    (N'dw', N'FactPurchaseReceipt', 'PK', N'PK_FactPurchaseReceipt', N'PurchaseReceiptFactID ASC'),
    (N'dw', N'FactInventoryTransaction', 'PK', N'PK_FactInventoryTransaction', N'InventoryTxnFactID ASC'),
    (N'dw', N'FactDelivery', 'PK', N'PK_FactDelivery', N'DeliveryFactID ASC'),
    (N'stg', N'DistributionCentre', 'PK', N'PK_stg_DistributionCentre', N'StagingID ASC'),
    (N'stg', N'Supplier', 'PK', N'PK_stg_Supplier', N'StagingID ASC'),
    (N'stg', N'Product', 'PK', N'PK_stg_Product', N'StagingID ASC'),
    (N'stg', N'Customer', 'PK', N'PK_stg_Customer', N'StagingID ASC'),
    (N'stg', N'Carrier', 'PK', N'PK_stg_Carrier', N'StagingID ASC'),
    (N'stg', N'SalesOrderLine', 'PK', N'PK_stg_SalesOrderLine', N'StagingID ASC'),
    (N'stg', N'PurchaseOrderLine', 'PK', N'PK_stg_PurchaseOrderLine', N'StagingID ASC'),
    (N'stg', N'PurchaseReceiptLine', 'PK', N'PK_stg_PurchaseReceiptLine', N'StagingID ASC'),
    (N'stg', N'InventoryTransaction', 'PK', N'PK_stg_InventoryTransaction', N'StagingID ASC'),
    (N'stg', N'DeliveryLine', 'PK', N'PK_stg_DeliveryLine', N'StagingID ASC'),
    (N'dw', N'DimDate', 'UQ', N'UQ_DimDate_FullDate', N'FullDate ASC'),
    (N'dw', N'DimDistributionCentre', 'UQ', N'UQ_DimDistributionCentre_Code', N'CentreCode ASC'),
    (N'dw', N'DimSupplier', 'UQ', N'UQ_DimSupplier_Code', N'SupplierCode ASC'),
    (N'dw', N'DimCarrier', 'UQ', N'UQ_DimCarrier_Code', N'CarrierCode ASC'),
    (N'dw', N'FactSales', 'UQ', N'UQ_FactSales_SourceKey', N'SourceSystemCode ASC, SourceOrderLineID ASC'),
    (N'dw', N'FactPurchase', 'UQ', N'UQ_FactPurchase_SourceKey', N'SourceSystemCode ASC, SourcePurchaseOrderLineID ASC'),
    (N'dw', N'FactPurchaseReceipt', 'UQ', N'UQ_FactPurchaseReceipt_SourceKey', N'SourceSystemCode ASC, SourceReceiptLineID ASC'),
    (N'dw', N'FactInventoryTransaction', 'UQ', N'UQ_FactInvTxn_SourceID', N'InventoryTransactionID ASC'),
    (N'dw', N'FactInventoryTransaction', 'UQ', N'UQ_FactInvTxn_PostingRef', N'PostingReference ASC'),
    (N'dw', N'FactDelivery', 'UQ', N'UQ_FactDelivery_SourceKey', N'SourceSystemCode ASC, SourceDeliveryLineID ASC');

DECLARE @ActKeys TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [KType] VARCHAR(4), [KName] SYSNAME, [KCols] NVARCHAR(400));
INSERT INTO @ActKeys
SELECT s.name COLLATE DATABASE_DEFAULT, t.name COLLATE DATABASE_DEFAULT, kc.type COLLATE DATABASE_DEFAULT, kc.name COLLATE DATABASE_DEFAULT,
       STRING_AGG(CONCAT(c.name COLLATE DATABASE_DEFAULT, N' ', CASE WHEN ic.is_descending_key = 1 THEN N'DESC' ELSE N'ASC' END), N', ')
           WITHIN GROUP (ORDER BY ic.key_ordinal)
FROM sys.key_constraints kc JOIN sys.tables t ON t.object_id = kc.parent_object_id
JOIN sys.schemas s ON s.schema_id = t.schema_id
JOIN sys.index_columns ic ON ic.object_id = kc.parent_object_id AND ic.index_id = kc.unique_index_id
JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
WHERE s.name IN (N'stg', N'dw')
GROUP BY s.name, t.name, kc.type, kc.name;

SELECT N'KEY_DRIFT' AS [DriftType], e.[KName], a.[KName] AS [ActName], e.[KCols] AS [ExpCols], a.[KCols] AS [ActCols]
FROM @ExpKeys e FULL OUTER JOIN @ActKeys a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[KType] = e.[KType] AND a.[KName] = e.[KName]
WHERE e.[KName] IS NULL OR a.[KName] IS NULL OR e.[KCols] <> a.[KCols];
SELECT @Issues += (
    SELECT COUNT(*) FROM @ExpKeys e FULL OUTER JOIN @ActKeys a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[KType] = e.[KType] AND a.[KName] = e.[KName]
    WHERE e.[KName] IS NULL OR a.[KName] IS NULL OR e.[KCols] <> a.[KCols]
);

/* --- 4. FK definitions, ordered pairs, and trust --- */
DECLARE @ExpFks TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [FkName] SYSNAME, [RefTbl] SYSNAME, [Pairs] NVARCHAR(400));
INSERT INTO @ExpFks VALUES
    (N'dw', N'FactSales', N'FK_FactSales_OrderDate', N'dw.DimDate', N'OrderDateKey->DateKey'),
    (N'dw', N'FactSales', N'FK_FactSales_RequiredDate', N'dw.DimDate', N'RequiredDeliveryDateKey->DateKey'),
    (N'dw', N'FactSales', N'FK_FactSales_Customer', N'dw.DimCustomer', N'CustomerKey->CustomerKey'),
    (N'dw', N'FactSales', N'FK_FactSales_Product', N'dw.DimProduct', N'ProductKey->ProductKey'),
    (N'dw', N'FactSales', N'FK_FactSales_DC', N'dw.DimDistributionCentre', N'DistributionCentreKey->DistributionCentreKey'),
    (N'dw', N'FactPurchase', N'FK_FactPurchase_OrderDate', N'dw.DimDate', N'OrderDateKey->DateKey'),
    (N'dw', N'FactPurchase', N'FK_FactPurchase_ExpectedDate', N'dw.DimDate', N'ExpectedDeliveryDateKey->DateKey'),
    (N'dw', N'FactPurchase', N'FK_FactPurchase_Supplier', N'dw.DimSupplier', N'SupplierKey->SupplierKey'),
    (N'dw', N'FactPurchase', N'FK_FactPurchase_Product', N'dw.DimProduct', N'ProductKey->ProductKey'),
    (N'dw', N'FactPurchase', N'FK_FactPurchase_DC', N'dw.DimDistributionCentre', N'DistributionCentreKey->DistributionCentreKey'),
    (N'dw', N'FactPurchaseReceipt', N'FK_FactPR_ReceiptDate', N'dw.DimDate', N'ReceiptDateKey->DateKey'),
    (N'dw', N'FactPurchaseReceipt', N'FK_FactPR_OrderDate', N'dw.DimDate', N'OrderDateKey->DateKey'),
    (N'dw', N'FactPurchaseReceipt', N'FK_FactPR_ExpectedDate', N'dw.DimDate', N'ExpectedDeliveryDateKey->DateKey'),
    (N'dw', N'FactPurchaseReceipt', N'FK_FactPR_ExpiryDate', N'dw.DimDate', N'ExpiryDateKey->DateKey'),
    (N'dw', N'FactPurchaseReceipt', N'FK_FactPR_Supplier', N'dw.DimSupplier', N'SupplierKey->SupplierKey'),
    (N'dw', N'FactPurchaseReceipt', N'FK_FactPR_Product', N'dw.DimProduct', N'ProductKey->ProductKey'),
    (N'dw', N'FactPurchaseReceipt', N'FK_FactPR_DC', N'dw.DimDistributionCentre', N'DistributionCentreKey->DistributionCentreKey'),
    (N'dw', N'FactInventoryTransaction', N'FK_FactInvTxn_OccurredDate', N'dw.DimDate', N'OccurredDateKey->DateKey'),
    (N'dw', N'FactInventoryTransaction', N'FK_FactInvTxn_PostedDate', N'dw.DimDate', N'PostedDateKey->DateKey'),
    (N'dw', N'FactInventoryTransaction', N'FK_FactInvTxn_ExpiryDate', N'dw.DimDate', N'ExpiryDateKey->DateKey'),
    (N'dw', N'FactInventoryTransaction', N'FK_FactInvTxn_Product', N'dw.DimProduct', N'ProductKey->ProductKey'),
    (N'dw', N'FactInventoryTransaction', N'FK_FactInvTxn_DC', N'dw.DimDistributionCentre', N'DistributionCentreKey->DistributionCentreKey'),
    (N'dw', N'FactDelivery', N'FK_FactDelivery_PlannedDate', N'dw.DimDate', N'PlannedDeliveryDateKey->DateKey'),
    (N'dw', N'FactDelivery', N'FK_FactDelivery_DispatchedDate', N'dw.DimDate', N'DispatchedDateKey->DateKey'),
    (N'dw', N'FactDelivery', N'FK_FactDelivery_DeliveredDate', N'dw.DimDate', N'DeliveredDateKey->DateKey'),
    (N'dw', N'FactDelivery', N'FK_FactDelivery_OrderDate', N'dw.DimDate', N'OrderDateKey->DateKey'),
    (N'dw', N'FactDelivery', N'FK_FactDelivery_Customer', N'dw.DimCustomer', N'CustomerKey->CustomerKey'),
    (N'dw', N'FactDelivery', N'FK_FactDelivery_Product', N'dw.DimProduct', N'ProductKey->ProductKey'),
    (N'dw', N'FactDelivery', N'FK_FactDelivery_DC', N'dw.DimDistributionCentre', N'DistributionCentreKey->DistributionCentreKey'),
    (N'dw', N'FactDelivery', N'FK_FactDelivery_Carrier', N'dw.DimCarrier', N'CarrierKey->CarrierKey');

DECLARE @ActFks TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [FkName] SYSNAME, [RefTbl] SYSNAME, [Pairs] NVARCHAR(400), [Dis] BIT, [NoTrust] BIT);
INSERT INTO @ActFks
SELECT ps.name COLLATE DATABASE_DEFAULT, pt.name COLLATE DATABASE_DEFAULT, fk.name COLLATE DATABASE_DEFAULT,
       (rs.name + N'.' + rt.name) COLLATE DATABASE_DEFAULT,
       STRING_AGG(CONCAT(pc.name COLLATE DATABASE_DEFAULT, N'->', rc.name COLLATE DATABASE_DEFAULT), N', ')
           WITHIN GROUP (ORDER BY fkc.constraint_column_id),
       fk.is_disabled, fk.is_not_trusted
FROM sys.foreign_keys fk JOIN sys.tables pt ON pt.object_id = fk.parent_object_id
JOIN sys.schemas ps ON ps.schema_id = pt.schema_id JOIN sys.tables rt ON rt.object_id = fk.referenced_object_id
JOIN sys.schemas rs ON rs.schema_id = rt.schema_id JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
WHERE ps.name IN (N'stg', N'dw')
GROUP BY ps.name, pt.name, fk.name, rs.name, rt.name, fk.is_disabled, fk.is_not_trusted;

SELECT N'FK_DRIFT' AS [DriftType], e.[FkName], e.[RefTbl] AS [ExpRef], a.[RefTbl] AS [ActRef], e.[Pairs] AS [ExpPairs], a.[Pairs] AS [ActPairs], a.[Dis], a.[NoTrust]
FROM @ExpFks e FULL OUTER JOIN @ActFks a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[FkName] = e.[FkName]
WHERE e.[FkName] IS NULL OR a.[FkName] IS NULL OR e.[RefTbl] <> a.[RefTbl] OR e.[Pairs] <> a.[Pairs] OR a.[Dis] = 1 OR a.[NoTrust] = 1;
SELECT @Issues += (
    SELECT COUNT(*) FROM @ExpFks e FULL OUTER JOIN @ActFks a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[FkName] = e.[FkName]
    WHERE e.[FkName] IS NULL OR a.[FkName] IS NULL OR e.[RefTbl] <> a.[RefTbl] OR e.[Pairs] <> a.[Pairs] OR a.[Dis] = 1 OR a.[NoTrust] = 1
);

/* --- 5. CHECK constraints (trust + SQL Server 2025 normalized OR form) --- */
DECLARE @ExpCk TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [CkName] SYSNAME, [NormExpr] NVARCHAR(MAX));
INSERT INTO @ExpCk VALUES
    (N'dw', N'DimDate', N'CK_DimDate_QuarterNumber', N'QUARTERNUMBER>=1ANDQUARTERNUMBER<=4'),
    (N'dw', N'DimDate', N'CK_DimDate_MonthNumber', N'MONTHNUMBER>=1ANDMONTHNUMBER<=12'),
    (N'dw', N'DimDate', N'CK_DimDate_DayOfMonth', N'DAYOFMONTH>=1ANDDAYOFMONTH<=31'),
    (N'dw', N'DimDistributionCentre', N'CK_DimDC_Code_NotBlank', N'LENLTRIMRTRIMCENTRECODE>0'),
    (N'dw', N'DimSupplier', N'CK_DimSupplier_Code_NotBlank', N'LENLTRIMRTRIMSUPPLIERCODE>0'),
    (N'dw', N'DimProduct', N'CK_DimProduct_Code_NotBlank', N'LENLTRIMRTRIMPRODUCTCODE>0'),
    (N'dw', N'DimProduct', N'CK_DimProduct_UnitCost_NonNeg', N'UNITCOST>=0'),
    (N'dw', N'DimProduct', N'CK_DimProduct_UnitPrice_NonNeg', N'UNITPRICE>=0'),
    (N'dw', N'DimProduct', N'CK_DimProduct_EffectiveRange', N'EFFECTIVETOUTC>EFFECTIVEFROMUTC'),
    (N'dw', N'DimCustomer', N'CK_DimCustomer_Code_NotBlank', N'LENLTRIMRTRIMCUSTOMERCODE>0'),
    (N'dw', N'DimCustomer', N'CK_DimCustomer_EffectiveRange', N'EFFECTIVETOUTC>EFFECTIVEFROMUTC'),
    (N'dw', N'DimCarrier', N'CK_DimCarrier_Code_NotBlank', N'LENLTRIMRTRIMCARRIERCODE>0'),
    (N'dw', N'FactSales', N'CK_FactSales_OrderedQty', N'ORDEREDQUANTITY>0'),
    (N'dw', N'FactPurchase', N'CK_FactPurchase_OrderedQty', N'ORDEREDQUANTITY>0'),
    (N'dw', N'FactPurchaseReceipt', N'CK_FactPR_QtyBalance', N'RECEIVEDQUANTITY=ACCEPTEDQUANTITY+REJECTEDQUANTITY'),
    (N'dw', N'FactInventoryTransaction', N'CK_FactInvTxn_MovementType', N'MOVEMENTTYPE=''TRANSFERRECEIPT''ORMOVEMENTTYPE=''TRANSFERDISPATCH''ORMOVEMENTTYPE=''ADJUSTMENTDECREASE''ORMOVEMENTTYPE=''ADJUSTMENTINCREASE''ORMOVEMENTTYPE=''SALESFULFILMENT''ORMOVEMENTTYPE=''RECEIPT'''),
    (N'dw', N'FactInventoryTransaction', N'CK_FactInvTxn_QtySplit', N'QUANTITYCHANGE=INBOUNDQUANTITY-OUTBOUNDQUANTITY'),
    (N'dw', N'FactDelivery', N'CK_FactDelivery_OutcomeBalance', N'DELIVEREDQUANTITY+RETURNEDQUANTITY<=DISPATCHEDQUANTITY');

DECLARE @ActCk TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [CkName] SYSNAME, [NormExpr] NVARCHAR(MAX), [Dis] BIT, [NoTrust] BIT);
INSERT INTO @ActCk
SELECT s.name COLLATE DATABASE_DEFAULT, t.name COLLATE DATABASE_DEFAULT, ck.name COLLATE DATABASE_DEFAULT,
       UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ck.definition COLLATE DATABASE_DEFAULT, N' ', N''), N'(', N''), N')', N''), N'[', N''), N']', N''), NCHAR(13), N''), NCHAR(10), N''), NCHAR(9), N'')),
       ck.is_disabled, ck.is_not_trusted
FROM sys.check_constraints ck JOIN sys.tables t ON t.object_id = ck.parent_object_id
JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name IN (N'stg', N'dw');

SELECT N'CHECK_DRIFT' AS [DriftType], e.[CkName], e.[NormExpr] AS [ExpNorm], a.[NormExpr] AS [ActNorm], a.[Dis], a.[NoTrust]
FROM @ExpCk e FULL OUTER JOIN @ActCk a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[CkName] = e.[CkName]
WHERE e.[CkName] IS NULL OR a.[CkName] IS NULL OR a.[Dis] = 1 OR a.[NoTrust] = 1 OR a.[NormExpr] <> e.[NormExpr];
SELECT @Issues += (
    SELECT COUNT(*) FROM @ExpCk e FULL OUTER JOIN @ActCk a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[CkName] = e.[CkName]
    WHERE e.[CkName] IS NULL OR a.[CkName] IS NULL OR a.[Dis] = 1 OR a.[NoTrust] = 1 OR a.[NormExpr] <> e.[NormExpr]
);

/* --- 6. DEFAULT constraints --- */
DECLARE @ExpDf TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [Col] SYSNAME, [DfName] SYSNAME, [NormExpr] NVARCHAR(400));
INSERT INTO @ExpDf VALUES
    (N'dw', N'DimDate', N'IsSentinel', N'DF_DimDate_IsSentinel', N'0'),
    (N'dw', N'DimDistributionCentre', N'IsInferred', N'DF_DimDC_IsInferred', N'0'),
    (N'dw', N'DimDistributionCentre', N'CreatedAtUtc', N'DF_DimDC_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'DimDistributionCentre', N'ModifiedAtUtc', N'DF_DimDC_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'DimSupplier', N'IsInferred', N'DF_DimSupplier_IsInferred', N'0'),
    (N'dw', N'DimSupplier', N'CreatedAtUtc', N'DF_DimSupplier_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'DimSupplier', N'ModifiedAtUtc', N'DF_DimSupplier_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'DimProduct', N'IsCurrent', N'DF_DimProduct_IsCurrent', N'1'),
    (N'dw', N'DimProduct', N'IsInferred', N'DF_DimProduct_IsInferred', N'0'),
    (N'dw', N'DimProduct', N'CreatedAtUtc', N'DF_DimProduct_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'DimProduct', N'ModifiedAtUtc', N'DF_DimProduct_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'DimCustomer', N'IsCurrent', N'DF_DimCustomer_IsCurrent', N'1'),
    (N'dw', N'DimCustomer', N'IsInferred', N'DF_DimCustomer_IsInferred', N'0'),
    (N'dw', N'DimCustomer', N'CreatedAtUtc', N'DF_DimCustomer_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'DimCustomer', N'ModifiedAtUtc', N'DF_DimCustomer_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'DimCarrier', N'IsInferred', N'DF_DimCarrier_IsInferred', N'0'),
    (N'dw', N'DimCarrier', N'CreatedAtUtc', N'DF_DimCarrier_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'DimCarrier', N'ModifiedAtUtc', N'DF_DimCarrier_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'FactSales', N'CreatedAtUtc', N'DF_FactSales_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'FactSales', N'ModifiedAtUtc', N'DF_FactSales_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'FactPurchase', N'CreatedAtUtc', N'DF_FactPurchase_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'FactPurchase', N'ModifiedAtUtc', N'DF_FactPurchase_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'FactPurchaseReceipt', N'CreatedAtUtc', N'DF_FactPurchaseReceipt_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'FactPurchaseReceipt', N'ModifiedAtUtc', N'DF_FactPurchaseReceipt_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'FactInventoryTransaction', N'CreatedAtUtc', N'DF_FactInvTxn_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'FactDelivery', N'CreatedAtUtc', N'DF_FactDelivery_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'dw', N'FactDelivery', N'ModifiedAtUtc', N'DF_FactDelivery_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'DistributionCentre', N'ExtractedAtUtc', N'DF_stg_DC_ExtractedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'Supplier', N'ExtractedAtUtc', N'DF_stg_Supplier_ExtractedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'Product', N'ExtractedAtUtc', N'DF_stg_Product_ExtractedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'Customer', N'ExtractedAtUtc', N'DF_stg_Customer_ExtractedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'Carrier', N'ExtractedAtUtc', N'DF_stg_Carrier_ExtractedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'SalesOrderLine', N'ExtractedAtUtc', N'DF_stg_SalesOrderLine_ExtractedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'PurchaseOrderLine', N'ExtractedAtUtc', N'DF_stg_POLine_ExtractedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'PurchaseReceiptLine', N'ExtractedAtUtc', N'DF_stg_PRLine_ExtractedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'InventoryTransaction', N'ExtractedAtUtc', N'DF_stg_InvTxn_ExtractedAtUtc', N'SYSUTCDATETIME'),
    (N'stg', N'DeliveryLine', N'ExtractedAtUtc', N'DF_stg_DeliveryLine_ExtractedAtUtc', N'SYSUTCDATETIME');

DECLARE @ActDf TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [Col] SYSNAME, [DfName] SYSNAME, [NormExpr] NVARCHAR(400));
INSERT INTO @ActDf
SELECT s.name COLLATE DATABASE_DEFAULT, t.name COLLATE DATABASE_DEFAULT, c.name COLLATE DATABASE_DEFAULT, dc.name COLLATE DATABASE_DEFAULT,
       UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(dc.definition COLLATE DATABASE_DEFAULT, N' ', N''), N'(', N''), N')', N''), N'[', N''), N']', N''))
FROM sys.default_constraints dc JOIN sys.tables t ON t.object_id = dc.parent_object_id
JOIN sys.schemas s ON s.schema_id = t.schema_id JOIN sys.columns c ON c.object_id = dc.parent_object_id AND c.column_id = dc.parent_column_id
WHERE s.name IN (N'stg', N'dw');

SELECT N'DEFAULT_DRIFT' AS [DriftType], e.[DfName], e.[Col] AS [ExpCol], a.[Col] AS [ActCol], e.[NormExpr] AS [ExpNorm], a.[NormExpr] AS [ActNorm]
FROM @ExpDf e FULL OUTER JOIN @ActDf a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[DfName] = e.[DfName]
WHERE e.[DfName] IS NULL OR a.[DfName] IS NULL OR e.[Col] <> a.[Col] OR e.[NormExpr] <> a.[NormExpr];
SELECT @Issues += (
    SELECT COUNT(*) FROM @ExpDf e FULL OUTER JOIN @ActDf a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[DfName] = e.[DfName]
    WHERE e.[DfName] IS NULL OR a.[DfName] IS NULL OR e.[Col] <> a.[Col] OR e.[NormExpr] <> a.[NormExpr]
);

/* --- 7. Nonclustered indexes (separate KeyAgg & IncAgg CTEs — avoids Msg 8711) --- */
DECLARE @ExpIx TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [IxName] SYSNAME, [IsUnique] BIT, [KeyCols] NVARCHAR(400), [IncCols] NVARCHAR(400), [NormFilter] NVARCHAR(400));
INSERT INTO @ExpIx VALUES
    (N'dw', N'DimProduct', N'IX_DimProduct_Code_Current', 1, N'ProductCode ASC', N'', N'ISCURRENT=1'),
    (N'dw', N'DimProduct', N'IX_DimProduct_Code_Effective', 0, N'ProductCode ASC, EffectiveFromUtc ASC, EffectiveToUtc ASC', N'ProductKey, IsCurrent, IsInferred', N''),
    (N'dw', N'DimCustomer', N'IX_DimCustomer_Code_Current', 1, N'CustomerCode ASC', N'', N'ISCURRENT=1'),
    (N'dw', N'DimCustomer', N'IX_DimCustomer_Code_Effective', 0, N'CustomerCode ASC, EffectiveFromUtc ASC, EffectiveToUtc ASC', N'CustomerKey, IsCurrent, IsInferred', N''),
    (N'dw', N'FactSales', N'IX_FactSales_OrderDate_Product', 0, N'OrderDateKey ASC, ProductKey ASC', N'CustomerKey, DistributionCentreKey, OrderedQuantity, NetLineTotal, IsOrderDeleted, IsLineDeleted', N''),
    (N'dw', N'FactSales', N'IX_FactSales_Customer_OrderDate', 0, N'CustomerKey ASC, OrderDateKey DESC', N'NetLineTotal, LineTotalWithTax', N''),
    (N'dw', N'FactPurchase', N'IX_FactPurchase_OrderDate_Supplier', 0, N'OrderDateKey ASC, SupplierKey ASC', N'ProductKey, DistributionCentreKey, OrderedQuantity, NetLineTotal, IsOrderDeleted, IsLineDeleted', N''),
    (N'dw', N'FactPurchaseReceipt', N'IX_FactPR_ReceiptDate_Supplier', 0, N'ReceiptDateKey ASC, SupplierKey ASC', N'ProductKey, ReceivedQuantity, AcceptedQuantity, RejectedQuantity, IsOnTime', N''),
    (N'dw', N'FactInventoryTransaction', N'IX_FactInvTxn_OccurredDate_Product', 0, N'OccurredDateKey ASC, ProductKey ASC', N'DistributionCentreKey, MovementType, QuantityChange, InboundQuantity, OutboundQuantity', N''),
    (N'dw', N'FactDelivery', N'IX_FactDelivery_PlannedDate_Carrier', 0, N'PlannedDeliveryDateKey ASC, CarrierKey ASC', N'DistributionCentreKey, DeliveryStatus, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity, IsOTIF', N''),
    (N'dw', N'FactDelivery', N'IX_FactDelivery_SalesOrderLineID', 0, N'SalesOrderLineID ASC', N'DispatchedQuantity, DeliveredQuantity, ReturnedQuantity', N''),
    (N'stg', N'DistributionCentre', N'IX_stg_DC_BatchID_Code', 0, N'BatchID ASC, CentreCode ASC', N'', N''),
    (N'stg', N'Supplier', N'IX_stg_Supplier_BatchID_Code', 0, N'BatchID ASC, SupplierCode ASC', N'', N''),
    (N'stg', N'Product', N'IX_stg_Product_BatchID_Code', 0, N'BatchID ASC, ProductCode ASC', N'', N''),
    (N'stg', N'Customer', N'IX_stg_Customer_BatchID_Code', 0, N'BatchID ASC, CustomerCode ASC', N'', N''),
    (N'stg', N'Carrier', N'IX_stg_Carrier_BatchID_Code', 0, N'BatchID ASC, CarrierCode ASC', N'', N''),
    (N'stg', N'SalesOrderLine', N'IX_stg_SalesOrderLine_BatchID_SourceKey', 0, N'BatchID ASC, SourceSystemCode ASC, SourceOrderLineID ASC', N'', N''),
    (N'stg', N'PurchaseOrderLine', N'IX_stg_POLine_BatchID_SourceKey', 0, N'BatchID ASC, SourceSystemCode ASC, SourcePurchaseOrderLineID ASC', N'', N''),
    (N'stg', N'PurchaseReceiptLine', N'IX_stg_PRLine_BatchID_SourceKey', 0, N'BatchID ASC, SourceSystemCode ASC, SourceReceiptLineID ASC', N'', N''),
    (N'stg', N'InventoryTransaction', N'IX_stg_InvTxn_BatchID_TxnID', 0, N'BatchID ASC, InventoryTransactionID ASC', N'', N''),
    (N'stg', N'DeliveryLine', N'IX_stg_DeliveryLine_BatchID_SourceKey', 0, N'BatchID ASC, SourceSystemCode ASC, SourceDeliveryLineID ASC', N'', N'');

DECLARE @ActIx TABLE ([Sch] SYSNAME, [Tbl] SYSNAME, [IxName] SYSNAME, [IsUnique] BIT, [KeyCols] NVARCHAR(400), [IncCols] NVARCHAR(400), [NormFilter] NVARCHAR(400));
;WITH KeyAgg AS (
    SELECT ic.object_id, ic.index_id,
           STRING_AGG(CONCAT(c.name COLLATE DATABASE_DEFAULT, N' ', CASE WHEN ic.is_descending_key = 1 THEN N'DESC' ELSE N'ASC' END), N', ')
               WITHIN GROUP (ORDER BY ic.key_ordinal) AS [KeyCols]
    FROM sys.index_columns ic JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
    JOIN sys.tables t ON t.object_id = ic.object_id JOIN sys.schemas s ON s.schema_id = t.schema_id
    WHERE s.name IN (N'stg', N'dw') AND ic.is_included_column = 0 AND ic.key_ordinal > 0
    GROUP BY ic.object_id, ic.index_id
),
IncAgg AS (
    SELECT ic.object_id, ic.index_id,
           STRING_AGG(c.name COLLATE DATABASE_DEFAULT, N', ')
               WITHIN GROUP (ORDER BY ic.index_column_id) AS [IncCols]
    FROM sys.index_columns ic JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
    JOIN sys.tables t ON t.object_id = ic.object_id JOIN sys.schemas s ON s.schema_id = t.schema_id
    WHERE s.name IN (N'stg', N'dw') AND ic.is_included_column = 1
    GROUP BY ic.object_id, ic.index_id
)
INSERT INTO @ActIx
SELECT s.name COLLATE DATABASE_DEFAULT, t.name COLLATE DATABASE_DEFAULT, i.name COLLATE DATABASE_DEFAULT,
       i.is_unique, ISNULL(k.[KeyCols], N''), ISNULL(inc.[IncCols], N''),
       UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(i.filter_definition COLLATE DATABASE_DEFAULT, N''), N' ', N''), N'(', N''), N')', N''), N'[', N''), N']', N''))
FROM sys.indexes i JOIN sys.tables t ON t.object_id = i.object_id
JOIN sys.schemas s ON s.schema_id = t.schema_id
LEFT JOIN KeyAgg k ON k.object_id = i.object_id AND k.index_id = i.index_id
LEFT JOIN IncAgg inc ON inc.object_id = i.object_id AND inc.index_id = i.index_id
WHERE s.name IN (N'stg', N'dw') AND i.type = 2 AND i.is_primary_key = 0 AND i.is_unique_constraint = 0;

SELECT N'INDEX_DRIFT' AS [DriftType], e.[IxName], e.[KeyCols] AS [ExpKeys], a.[KeyCols] AS [ActKeys], e.[IncCols] AS [ExpInc], a.[IncCols] AS [ActInc], e.[NormFilter] AS [ExpFilter], a.[NormFilter] AS [ActFilter]
FROM @ExpIx e FULL OUTER JOIN @ActIx a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[IxName] = e.[IxName]
WHERE e.[IxName] IS NULL OR a.[IxName] IS NULL OR e.[IsUnique] <> a.[IsUnique]
   OR e.[KeyCols] <> a.[KeyCols] OR e.[IncCols] <> a.[IncCols] OR e.[NormFilter] <> a.[NormFilter];
SELECT @Issues += (
    SELECT COUNT(*) FROM @ExpIx e FULL OUTER JOIN @ActIx a ON a.[Sch] = e.[Sch] AND a.[Tbl] = e.[Tbl] AND a.[IxName] = e.[IxName]
    WHERE e.[IxName] IS NULL OR a.[IxName] IS NULL OR e.[IsUnique] <> a.[IsUnique]
       OR e.[KeyCols] <> a.[KeyCols] OR e.[IncCols] <> a.[IncCols] OR e.[NormFilter] <> a.[NormFilter]
);

IF @Issues > 0
BEGIN
    DECLARE @FailMsg NVARCHAR(200) =
        N'Warehouse Database Verification FAILED with ' + CAST(@Issues AS NVARCHAR(20)) + N' drift issue(s).';
    THROW 50050, @FailMsg, 1;
END;

PRINT N'=== Warehouse Database Verification PASSED (0 drift issues in DE_FOOD_DW) ===';
GO
