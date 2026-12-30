/*
    Schema Verification Script : verify_procurement_schema.sql
    Target Database            : DE_FOOD_SOURCE_DEV (or DE_FOOD_SOURCE after approved deploy)
    Safety                     : 100% READ-ONLY against user objects (uses local #temp tables only).
    Failure Behaviour          : Calls THROW 50030 when ANY check fails or ANY drift exists,
                                 returning a non-zero exit code when executed with sqlcmd -b.
*/

SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;

DECLARE @FailureCount INT = 0;
PRINT N'=== Procurement Schema Verification: ' + DB_NAME() + N' ===';

/* 1. Summary Object Counts */
DECLARE @ExpectedCounts TABLE (CheckName VARCHAR(55), ExpectedCount INT, ActualCount INT);
INSERT INTO @ExpectedCounts (CheckName, ExpectedCount, ActualCount) VALUES
    ('Tables (procurement)', 4, (SELECT COUNT(*) FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'procurement' AND t.name IN ('PurchaseOrder','PurchaseOrderLine','PurchaseReceipt','PurchaseReceiptLine'))),
    ('Views (procurement)', 1, (SELECT COUNT(*) FROM sys.views v JOIN sys.schemas s ON v.schema_id = s.schema_id WHERE s.name = 'procurement' AND v.name = 'vw_PurchaseOrderReconciliation')),
    ('Columns (procurement)', 63, (SELECT COUNT(*) FROM sys.columns c JOIN sys.tables t ON c.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'procurement' AND t.name IN ('PurchaseOrder','PurchaseOrderLine','PurchaseReceipt','PurchaseReceiptLine'))),
    ('Primary Keys (procurement)', 4, (SELECT COUNT(*) FROM sys.key_constraints kc JOIN sys.tables t ON kc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'procurement' AND kc.type = 'PK')),
    ('Unique Constraints (procurement)', 10, (SELECT COUNT(*) FROM sys.key_constraints kc JOIN sys.tables t ON kc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'procurement' AND kc.type = 'UQ')),
    ('Foreign Keys (procurement)', 7, (SELECT COUNT(*) FROM sys.foreign_keys fk JOIN sys.tables t ON fk.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'procurement')),
    ('CHECK Constraints (procurement)', 19, (SELECT COUNT(*) FROM sys.check_constraints ck JOIN sys.tables t ON ck.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'procurement')),
    ('DEFAULT Constraints (procurement)', 25, (SELECT COUNT(*) FROM sys.default_constraints dc JOIN sys.tables t ON dc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'procurement')),
    ('Nonclustered Indexes (procurement, non-UQ)', 10, (SELECT COUNT(*) FROM sys.indexes i JOIN sys.tables t ON i.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'procurement' AND i.type_desc = 'NONCLUSTERED' AND i.is_unique_constraint = 0));

SELECT CheckName, ExpectedCount, ActualCount, CASE WHEN ExpectedCount = ActualCount THEN 'PASS' ELSE 'FAIL' END AS Status FROM @ExpectedCounts;
SELECT @FailureCount += COUNT(*) FROM @ExpectedCounts WHERE ExpectedCount <> ActualCount;

/* 2. Column-Level Baseline Diff */
DECLARE @ExpectedCols TABLE (TableName SYSNAME, ColumnName SYSNAME, TypeName SYSNAME, MaxLength SMALLINT, [Precision] TINYINT, Scale TINYINT, IsNullable BIT, IsIdentity BIT, IsComputed BIT);
INSERT INTO @ExpectedCols VALUES
    ('PurchaseOrder','PurchaseOrderID','bigint',8,19,0,0,1,0),
    ('PurchaseOrder','SourceSystemCode','varchar',30,0,0,0,0,0),
    ('PurchaseOrder','SourcePurchaseOrderID','varchar',50,0,0,0,0,0),
    ('PurchaseOrder','PurchaseOrderNumber','varchar',40,0,0,0,0,0),
    ('PurchaseOrder','SupplierID','int',4,10,0,0,0,0),
    ('PurchaseOrder','DistributionCentreID','int',4,10,0,0,0,0),
    ('PurchaseOrder','OrderDate','date',3,10,0,0,0,0),
    ('PurchaseOrder','ExpectedDeliveryDate','date',3,10,0,0,0,0),
    ('PurchaseOrder','OrderStatus','varchar',25,0,0,0,0,0),
    ('PurchaseOrder','CurrencyCode','char',3,0,0,0,0,0),
    ('PurchaseOrder','SubTotalAmount','decimal',9,19,4,0,0,0),
    ('PurchaseOrder','DiscountTotalAmount','decimal',9,19,4,0,0,0),
    ('PurchaseOrder','TaxTotalAmount','decimal',9,19,4,0,0,0),
    ('PurchaseOrder','OrderTotalAmount','decimal',9,19,4,0,0,0),
    ('PurchaseOrder','IsDeleted','bit',1,1,0,0,0,0),
    ('PurchaseOrder','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('PurchaseOrder','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('PurchaseOrder','RowVer','timestamp',8,0,0,0,0,0),
    ('PurchaseOrderLine','PurchaseOrderLineID','bigint',8,19,0,0,1,0),
    ('PurchaseOrderLine','PurchaseOrderID','bigint',8,19,0,0,0,0),
    ('PurchaseOrderLine','LineNumber','int',4,10,0,0,0,0),
    ('PurchaseOrderLine','SourceSystemCode','varchar',30,0,0,0,0,0),
    ('PurchaseOrderLine','SourcePurchaseOrderLineID','varchar',60,0,0,0,0,0),
    ('PurchaseOrderLine','ProductID','int',4,10,0,0,0,0),
    ('PurchaseOrderLine','OrderedQuantity','decimal',9,18,3,0,0,0),
    ('PurchaseOrderLine','UnitCost','decimal',9,19,4,0,0,0),
    ('PurchaseOrderLine','DiscountRate','decimal',5,5,4,0,0,0),
    ('PurchaseOrderLine','DiscountAmount','decimal',9,19,4,0,0,0),
    ('PurchaseOrderLine','GrossLineAmount','decimal',9,19,4,1,0,1),
    ('PurchaseOrderLine','NetLineTotal','decimal',9,19,4,1,0,1),
    ('PurchaseOrderLine','IsDeleted','bit',1,1,0,0,0,0),
    ('PurchaseOrderLine','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('PurchaseOrderLine','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('PurchaseOrderLine','RowVer','timestamp',8,0,0,0,0,0),
    ('PurchaseReceipt','PurchaseReceiptID','bigint',8,19,0,0,1,0),
    ('PurchaseReceipt','SourceSystemCode','varchar',30,0,0,0,0,0),
    ('PurchaseReceipt','SourceReceiptID','varchar',50,0,0,0,0,0),
    ('PurchaseReceipt','ReceiptNumber','varchar',40,0,0,0,0,0),
    ('PurchaseReceipt','PurchaseOrderID','bigint',8,19,0,0,0,0),
    ('PurchaseReceipt','ReceiptDate','date',3,10,0,0,0,0),
    ('PurchaseReceipt','SupplierDeliveryNote','varchar',60,0,0,1,0,0),
    ('PurchaseReceipt','ReceiptStatus','varchar',20,0,0,0,0,0),
    ('PurchaseReceipt','IsDeleted','bit',1,1,0,0,0,0),
    ('PurchaseReceipt','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('PurchaseReceipt','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('PurchaseReceipt','RowVer','timestamp',8,0,0,0,0,0),
    ('PurchaseReceiptLine','PurchaseReceiptLineID','bigint',8,19,0,0,1,0),
    ('PurchaseReceiptLine','PurchaseReceiptID','bigint',8,19,0,0,0,0),
    ('PurchaseReceiptLine','PurchaseOrderID','bigint',8,19,0,0,0,0),
    ('PurchaseReceiptLine','PurchaseOrderLineID','bigint',8,19,0,0,0,0),
    ('PurchaseReceiptLine','LineNumber','int',4,10,0,0,0,0),
    ('PurchaseReceiptLine','SourceSystemCode','varchar',30,0,0,0,0,0),
    ('PurchaseReceiptLine','SourceReceiptLineID','varchar',60,0,0,0,0,0),
    ('PurchaseReceiptLine','ReceivedQuantity','decimal',9,18,3,0,0,0),
    ('PurchaseReceiptLine','AcceptedQuantity','decimal',9,18,3,0,0,0),
    ('PurchaseReceiptLine','RejectedQuantity','decimal',9,18,3,0,0,0),
    ('PurchaseReceiptLine','RejectionReason','varchar',200,0,0,1,0,0),
    ('PurchaseReceiptLine','LotNumber','varchar',50,0,0,1,0,0),
    ('PurchaseReceiptLine','ExpiryDate','date',3,10,0,1,0,0),
    ('PurchaseReceiptLine','IsDeleted','bit',1,1,0,0,0,0),
    ('PurchaseReceiptLine','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('PurchaseReceiptLine','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('PurchaseReceiptLine','RowVer','timestamp',8,0,0,0,0,0);
DECLARE @ColDiff INT = 0;
;WITH ActualCols AS (SELECT t.name AS TableName, c.name AS ColumnName, ty.name AS TypeName, c.max_length AS MaxLength, c.precision AS [Precision], c.scale AS Scale, c.is_nullable AS IsNullable, c.is_identity AS IsIdentity, c.is_computed AS IsComputed FROM sys.columns c JOIN sys.tables t ON c.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.types ty ON c.user_type_id = ty.user_type_id WHERE s.name = 'procurement'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_COL' AS DiffType, * FROM (SELECT * FROM @ExpectedCols EXCEPT SELECT * FROM ActualCols) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_COL', * FROM (SELECT * FROM ActualCols EXCEPT SELECT * FROM @ExpectedCols) a)
SELECT * INTO #ColDiffs FROM Diffs; SELECT @ColDiff = COUNT(*) FROM #ColDiffs; IF @ColDiff > 0 SELECT * FROM #ColDiffs; SET @FailureCount += @ColDiff; DROP TABLE #ColDiffs;

/* 3. Primary Key & Unique Constraint Diff */
DECLARE @ExpectedKeys TABLE (TableName SYSNAME, ConstraintName SYSNAME, ConstraintType VARCHAR(2), IndexType VARCHAR(20), KeyOrdinal TINYINT, ColumnName SYSNAME, IsDesc BIT);
INSERT INTO @ExpectedKeys VALUES
    ('PurchaseOrder','PK_PurchaseOrder','PK','CLUSTERED',1,'PurchaseOrderID',0),
    ('PurchaseOrder','UQ_PurchaseOrder_Number','UQ','NONCLUSTERED',1,'PurchaseOrderNumber',0),
    ('PurchaseOrder','UQ_PurchaseOrder_SourceKey','UQ','NONCLUSTERED',1,'SourceSystemCode',0),
    ('PurchaseOrder','UQ_PurchaseOrder_SourceKey','UQ','NONCLUSTERED',2,'SourcePurchaseOrderID',0),
    ('PurchaseOrderLine','PK_PurchaseOrderLine','PK','CLUSTERED',1,'PurchaseOrderLineID',0),
    ('PurchaseOrderLine','UQ_PurchaseOrderLine_OrderAndLine','UQ','NONCLUSTERED',1,'PurchaseOrderID',0),
    ('PurchaseOrderLine','UQ_PurchaseOrderLine_OrderAndLine','UQ','NONCLUSTERED',2,'PurchaseOrderLineID',0),
    ('PurchaseOrderLine','UQ_PurchaseOrderLine_OrderLineNumber','UQ','NONCLUSTERED',1,'PurchaseOrderID',0),
    ('PurchaseOrderLine','UQ_PurchaseOrderLine_OrderLineNumber','UQ','NONCLUSTERED',2,'LineNumber',0),
    ('PurchaseOrderLine','UQ_PurchaseOrderLine_SourceKey','UQ','NONCLUSTERED',1,'SourceSystemCode',0),
    ('PurchaseOrderLine','UQ_PurchaseOrderLine_SourceKey','UQ','NONCLUSTERED',2,'SourcePurchaseOrderLineID',0),
    ('PurchaseReceipt','PK_PurchaseReceipt','PK','CLUSTERED',1,'PurchaseReceiptID',0),
    ('PurchaseReceipt','UQ_PurchaseReceipt_Number','UQ','NONCLUSTERED',1,'ReceiptNumber',0),
    ('PurchaseReceipt','UQ_PurchaseReceipt_ReceiptAndOrder','UQ','NONCLUSTERED',1,'PurchaseReceiptID',0),
    ('PurchaseReceipt','UQ_PurchaseReceipt_ReceiptAndOrder','UQ','NONCLUSTERED',2,'PurchaseOrderID',0),
    ('PurchaseReceipt','UQ_PurchaseReceipt_SourceKey','UQ','NONCLUSTERED',1,'SourceSystemCode',0),
    ('PurchaseReceipt','UQ_PurchaseReceipt_SourceKey','UQ','NONCLUSTERED',2,'SourceReceiptID',0),
    ('PurchaseReceiptLine','PK_PurchaseReceiptLine','PK','CLUSTERED',1,'PurchaseReceiptLineID',0),
    ('PurchaseReceiptLine','UQ_PurchaseReceiptLine_ReceiptLineNumber','UQ','NONCLUSTERED',1,'PurchaseReceiptID',0),
    ('PurchaseReceiptLine','UQ_PurchaseReceiptLine_ReceiptLineNumber','UQ','NONCLUSTERED',2,'LineNumber',0),
    ('PurchaseReceiptLine','UQ_PurchaseReceiptLine_SourceKey','UQ','NONCLUSTERED',1,'SourceSystemCode',0),
    ('PurchaseReceiptLine','UQ_PurchaseReceiptLine_SourceKey','UQ','NONCLUSTERED',2,'SourceReceiptLineID',0);
DECLARE @KeyDiff INT = 0;
;WITH ActualKeys AS (SELECT t.name AS TableName, kc.name AS ConstraintName, kc.type COLLATE DATABASE_DEFAULT AS ConstraintType, i.type_desc COLLATE DATABASE_DEFAULT AS IndexType, ic.key_ordinal AS KeyOrdinal, c.name AS ColumnName, ic.is_descending_key AS IsDesc FROM sys.key_constraints kc JOIN sys.tables t ON kc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.indexes i ON kc.parent_object_id = i.object_id AND kc.unique_index_id = i.index_id JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id WHERE s.name = 'procurement'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_KEY' AS DiffType, * FROM (SELECT * FROM @ExpectedKeys EXCEPT SELECT * FROM ActualKeys) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_KEY', * FROM (SELECT * FROM ActualKeys EXCEPT SELECT * FROM @ExpectedKeys) a)
SELECT * INTO #KeyDiffs FROM Diffs; SELECT @KeyDiff = COUNT(*) FROM #KeyDiffs; IF @KeyDiff > 0 SELECT * FROM #KeyDiffs; SET @FailureCount += @KeyDiff; DROP TABLE #KeyDiffs;

/* 4. Foreign Key Diff (incl. composite column ordinals) & Trust Check */
DECLARE @ExpectedFKs TABLE (FKName SYSNAME, ChildTable SYSNAME, ChildColumn SYSNAME, ParentSchema SYSNAME, ParentTable SYSNAME, ParentColumn SYSNAME, ColOrd INT, OnDelete VARCHAR(30), OnUpdate VARCHAR(30), IsDisabled BIT, IsNotTrusted BIT);
INSERT INTO @ExpectedFKs VALUES
    ('FK_PurchaseOrder_DistributionCentre','PurchaseOrder','DistributionCentreID','core','DistributionCentre','DistributionCentreID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_PurchaseOrder_Supplier','PurchaseOrder','SupplierID','core','Supplier','SupplierID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_PurchaseOrderLine_Product','PurchaseOrderLine','ProductID','core','Product','ProductID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_PurchaseOrderLine_PurchaseOrder','PurchaseOrderLine','PurchaseOrderID','procurement','PurchaseOrder','PurchaseOrderID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_PurchaseReceipt_PurchaseOrder','PurchaseReceipt','PurchaseOrderID','procurement','PurchaseOrder','PurchaseOrderID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_PurchaseReceiptLine_OrderLine','PurchaseReceiptLine','PurchaseOrderID','procurement','PurchaseOrderLine','PurchaseOrderID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_PurchaseReceiptLine_OrderLine','PurchaseReceiptLine','PurchaseOrderLineID','procurement','PurchaseOrderLine','PurchaseOrderLineID',2,'NO_ACTION','NO_ACTION',0,0),
    ('FK_PurchaseReceiptLine_ReceiptOrder','PurchaseReceiptLine','PurchaseReceiptID','procurement','PurchaseReceipt','PurchaseReceiptID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_PurchaseReceiptLine_ReceiptOrder','PurchaseReceiptLine','PurchaseOrderID','procurement','PurchaseReceipt','PurchaseOrderID',2,'NO_ACTION','NO_ACTION',0,0);
DECLARE @FKDiff INT = 0;
;WITH ActualFKs AS (SELECT fk.name AS FKName, pt.name AS ChildTable, pc.name AS ChildColumn, rs.name AS ParentSchema, rt.name AS ParentTable, rc.name AS ParentColumn, fkc.constraint_column_id AS ColOrd, fk.delete_referential_action_desc COLLATE DATABASE_DEFAULT AS OnDelete, fk.update_referential_action_desc COLLATE DATABASE_DEFAULT AS OnUpdate, fk.is_disabled AS IsDisabled, fk.is_not_trusted AS IsNotTrusted FROM sys.foreign_keys fk JOIN sys.foreign_key_columns fkc ON fk.object_id = fkc.constraint_object_id JOIN sys.tables pt ON fkc.parent_object_id = pt.object_id JOIN sys.schemas ps ON pt.schema_id = ps.schema_id JOIN sys.columns pc ON fkc.parent_object_id = pc.object_id AND fkc.parent_column_id = pc.column_id JOIN sys.tables rt ON fkc.referenced_object_id = rt.object_id JOIN sys.schemas rs ON rt.schema_id = rs.schema_id JOIN sys.columns rc ON fkc.referenced_object_id = rc.object_id AND fkc.referenced_column_id = rc.column_id WHERE ps.name = 'procurement'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_FK' AS DiffType, * FROM (SELECT * FROM @ExpectedFKs EXCEPT SELECT * FROM ActualFKs) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_FK', * FROM (SELECT * FROM ActualFKs EXCEPT SELECT * FROM @ExpectedFKs) a)
SELECT * INTO #FKDiffs FROM Diffs; SELECT @FKDiff = COUNT(*) FROM #FKDiffs; IF @FKDiff > 0 SELECT * FROM #FKDiffs; SET @FailureCount += @FKDiff; DROP TABLE #FKDiffs;

/* 5. CHECK Constraint Exact-Definition Diff & Trust Check */
DECLARE @ExpectedChecks TABLE (TableName SYSNAME, CheckName SYSNAME, Definition NVARCHAR(MAX), IsDisabled BIT, IsNotTrusted BIT);
INSERT INTO @ExpectedChecks VALUES
    ('PurchaseOrder','CK_PurchaseOrder_CurrencyCode',N'(len([CurrencyCode])=(3))',0,0),
    ('PurchaseOrder','CK_PurchaseOrder_DiscountTotalAmount',N'([DiscountTotalAmount]>=(0) AND [DiscountTotalAmount]<=[SubTotalAmount])',0,0),
    ('PurchaseOrder','CK_PurchaseOrder_ExpectedDeliveryDate',N'([ExpectedDeliveryDate]>=[OrderDate])',0,0),
    ('PurchaseOrder','CK_PurchaseOrder_HeaderTotalMath',N'([OrderTotalAmount]=(([SubTotalAmount]-[DiscountTotalAmount])+[TaxTotalAmount]))',0,0),
    ('PurchaseOrder','CK_PurchaseOrder_OrderStatus',N'([OrderStatus]=''Cancelled'' OR [OrderStatus]=''Closed'' OR [OrderStatus]=''FullyReceived'' OR [OrderStatus]=''PartiallyReceived'' OR [OrderStatus]=''Approved'' OR [OrderStatus]=''Submitted'' OR [OrderStatus]=''Draft'')',0,0),
    ('PurchaseOrder','CK_PurchaseOrder_OrderTotalAmount',N'([OrderTotalAmount]>=(0))',0,0),
    ('PurchaseOrder','CK_PurchaseOrder_SubTotalAmount',N'([SubTotalAmount]>=(0))',0,0),
    ('PurchaseOrder','CK_PurchaseOrder_TaxTotalAmount',N'([TaxTotalAmount]>=(0))',0,0),
    ('PurchaseOrderLine','CK_PurchaseOrderLine_DiscountAmount',N'([DiscountAmount]>=(0) AND [DiscountAmount]<=round([OrderedQuantity]*[UnitCost],(4)))',0,0),
    ('PurchaseOrderLine','CK_PurchaseOrderLine_DiscountRate',N'([DiscountRate]>=(0) AND [DiscountRate]<=(1))',0,0),
    ('PurchaseOrderLine','CK_PurchaseOrderLine_LineNumber',N'([LineNumber]>(0))',0,0),
    ('PurchaseOrderLine','CK_PurchaseOrderLine_OrderedQuantity',N'([OrderedQuantity]>(0))',0,0),
    ('PurchaseOrderLine','CK_PurchaseOrderLine_UnitCost',N'([UnitCost]>=(0))',0,0),
    ('PurchaseReceipt','CK_PurchaseReceipt_ReceiptStatus',N'([ReceiptStatus]=''Cancelled'' OR [ReceiptStatus]=''Posted'' OR [ReceiptStatus]=''Inspected'' OR [ReceiptStatus]=''Received'' OR [ReceiptStatus]=''Draft'')',0,0),
    ('PurchaseReceiptLine','CK_PurchaseReceiptLine_AcceptedQuantity',N'([AcceptedQuantity]>=(0))',0,0),
    ('PurchaseReceiptLine','CK_PurchaseReceiptLine_LineNumber',N'([LineNumber]>(0))',0,0),
    ('PurchaseReceiptLine','CK_PurchaseReceiptLine_QuantityBalance',N'([ReceivedQuantity]=([AcceptedQuantity]+[RejectedQuantity]))',0,0),
    ('PurchaseReceiptLine','CK_PurchaseReceiptLine_ReceivedQuantity',N'([ReceivedQuantity]>(0))',0,0),
    ('PurchaseReceiptLine','CK_PurchaseReceiptLine_RejectedQuantity',N'([RejectedQuantity]>=(0))',0,0);
DECLARE @CheckDiff INT = 0;
;WITH ActualChecks AS (SELECT t.name AS TableName, ck.name AS CheckName, ck.definition COLLATE DATABASE_DEFAULT AS Definition, ck.is_disabled AS IsDisabled, ck.is_not_trusted AS IsNotTrusted FROM sys.check_constraints ck JOIN sys.tables t ON ck.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'procurement'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_CHECK' AS DiffType, * FROM (SELECT * FROM @ExpectedChecks EXCEPT SELECT * FROM ActualChecks) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_CHECK', * FROM (SELECT * FROM ActualChecks EXCEPT SELECT * FROM @ExpectedChecks) a)
SELECT * INTO #CheckDiffs FROM Diffs; SELECT @CheckDiff = COUNT(*) FROM #CheckDiffs; IF @CheckDiff > 0 SELECT * FROM #CheckDiffs; SET @FailureCount += @CheckDiff; DROP TABLE #CheckDiffs;

/* 6. DEFAULT Constraint Exact-Definition Diff */
DECLARE @ExpectedDefaults TABLE (TableName SYSNAME, ColumnName SYSNAME, DefaultName SYSNAME, Definition NVARCHAR(MAX));
INSERT INTO @ExpectedDefaults VALUES
    ('PurchaseOrder','CreatedAtUtc','DF_PurchaseOrder_CreatedAtUtc',N'(sysutcdatetime())'),
    ('PurchaseOrder','CurrencyCode','DF_PurchaseOrder_CurrencyCode',N'(''LKR'')'),
    ('PurchaseOrder','DiscountTotalAmount','DF_PurchaseOrder_DiscountTotalAmount',N'((0))'),
    ('PurchaseOrder','IsDeleted','DF_PurchaseOrder_IsDeleted',N'((0))'),
    ('PurchaseOrder','ModifiedAtUtc','DF_PurchaseOrder_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('PurchaseOrder','OrderStatus','DF_PurchaseOrder_OrderStatus',N'(''Draft'')'),
    ('PurchaseOrder','OrderTotalAmount','DF_PurchaseOrder_OrderTotalAmount',N'((0))'),
    ('PurchaseOrder','SourceSystemCode','DF_PurchaseOrder_SourceSystemCode',N'(''ERP_OPS'')'),
    ('PurchaseOrder','SubTotalAmount','DF_PurchaseOrder_SubTotalAmount',N'((0))'),
    ('PurchaseOrder','TaxTotalAmount','DF_PurchaseOrder_TaxTotalAmount',N'((0))'),
    ('PurchaseOrderLine','CreatedAtUtc','DF_PurchaseOrderLine_CreatedAtUtc',N'(sysutcdatetime())'),
    ('PurchaseOrderLine','DiscountAmount','DF_PurchaseOrderLine_DiscountAmount',N'((0))'),
    ('PurchaseOrderLine','DiscountRate','DF_PurchaseOrderLine_DiscountRate',N'((0))'),
    ('PurchaseOrderLine','IsDeleted','DF_PurchaseOrderLine_IsDeleted',N'((0))'),
    ('PurchaseOrderLine','ModifiedAtUtc','DF_PurchaseOrderLine_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('PurchaseOrderLine','SourceSystemCode','DF_PurchaseOrderLine_SourceSystemCode',N'(''ERP_OPS'')'),
    ('PurchaseReceipt','CreatedAtUtc','DF_PurchaseReceipt_CreatedAtUtc',N'(sysutcdatetime())'),
    ('PurchaseReceipt','IsDeleted','DF_PurchaseReceipt_IsDeleted',N'((0))'),
    ('PurchaseReceipt','ModifiedAtUtc','DF_PurchaseReceipt_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('PurchaseReceipt','ReceiptStatus','DF_PurchaseReceipt_ReceiptStatus',N'(''Received'')'),
    ('PurchaseReceipt','SourceSystemCode','DF_PurchaseReceipt_SourceSystemCode',N'(''ERP_OPS'')'),
    ('PurchaseReceiptLine','CreatedAtUtc','DF_PurchaseReceiptLine_CreatedAtUtc',N'(sysutcdatetime())'),
    ('PurchaseReceiptLine','IsDeleted','DF_PurchaseReceiptLine_IsDeleted',N'((0))'),
    ('PurchaseReceiptLine','ModifiedAtUtc','DF_PurchaseReceiptLine_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('PurchaseReceiptLine','SourceSystemCode','DF_PurchaseReceiptLine_SourceSystemCode',N'(''ERP_OPS'')');
DECLARE @DefaultDiff INT = 0;
;WITH ActualDefaults AS (SELECT t.name AS TableName, c.name AS ColumnName, dc.name AS DefaultName, dc.definition COLLATE DATABASE_DEFAULT AS Definition FROM sys.default_constraints dc JOIN sys.tables t ON dc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.columns c ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id WHERE s.name = 'procurement'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_DEFAULT' AS DiffType, * FROM (SELECT * FROM @ExpectedDefaults EXCEPT SELECT * FROM ActualDefaults) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_DEFAULT', * FROM (SELECT * FROM ActualDefaults EXCEPT SELECT * FROM @ExpectedDefaults) a)
SELECT * INTO #DefaultDiffs FROM Diffs; SELECT @DefaultDiff = COUNT(*) FROM #DefaultDiffs; IF @DefaultDiff > 0 SELECT * FROM #DefaultDiffs; SET @FailureCount += @DefaultDiff; DROP TABLE #DefaultDiffs;

/* 7. Nonclustered Index Key, Direction & Included-Column Diff */
DECLARE @ExpectedIXCols TABLE (TableName SYSNAME, IndexName SYSNAME, ColumnName SYSNAME, KeyOrdinal TINYINT, IsDesc BIT, IsInc BIT);
INSERT INTO @ExpectedIXCols VALUES
    ('PurchaseOrder','IX_PurchaseOrder_DistributionCentreID_OrderDate','DistributionCentreID',1,0,0),
    ('PurchaseOrder','IX_PurchaseOrder_DistributionCentreID_OrderDate','OrderDate',2,1,0),
    ('PurchaseOrder','IX_PurchaseOrder_ModifiedAtUtc','ModifiedAtUtc',1,0,0),
    ('PurchaseOrder','IX_PurchaseOrder_ModifiedAtUtc','PurchaseOrderID',2,0,0),
    ('PurchaseOrder','IX_PurchaseOrder_OrderDate_Status','OrderDate',1,0,0),
    ('PurchaseOrder','IX_PurchaseOrder_OrderDate_Status','OrderStatus',2,0,0),
    ('PurchaseOrder','IX_PurchaseOrder_OrderDate_Status','DistributionCentreID',0,0,1),
    ('PurchaseOrder','IX_PurchaseOrder_OrderDate_Status','OrderTotalAmount',0,0,1),
    ('PurchaseOrder','IX_PurchaseOrder_OrderDate_Status','SupplierID',0,0,1),
    ('PurchaseOrder','IX_PurchaseOrder_SupplierID_OrderDate','SupplierID',1,0,0),
    ('PurchaseOrder','IX_PurchaseOrder_SupplierID_OrderDate','OrderDate',2,1,0),
    ('PurchaseOrder','IX_PurchaseOrder_SupplierID_OrderDate','OrderStatus',0,0,1),
    ('PurchaseOrder','IX_PurchaseOrder_SupplierID_OrderDate','OrderTotalAmount',0,0,1),
    ('PurchaseOrderLine','IX_PurchaseOrderLine_ModifiedAtUtc','ModifiedAtUtc',1,0,0),
    ('PurchaseOrderLine','IX_PurchaseOrderLine_ModifiedAtUtc','PurchaseOrderLineID',2,0,0),
    ('PurchaseOrderLine','IX_PurchaseOrderLine_ProductID','ProductID',1,0,0),
    ('PurchaseOrderLine','IX_PurchaseOrderLine_ProductID','NetLineTotal',0,0,1),
    ('PurchaseOrderLine','IX_PurchaseOrderLine_ProductID','OrderedQuantity',0,0,1),
    ('PurchaseOrderLine','IX_PurchaseOrderLine_ProductID','PurchaseOrderID',0,0,1),
    ('PurchaseReceipt','IX_PurchaseReceipt_ModifiedAtUtc','ModifiedAtUtc',1,0,0),
    ('PurchaseReceipt','IX_PurchaseReceipt_ModifiedAtUtc','PurchaseReceiptID',2,0,0),
    ('PurchaseReceipt','IX_PurchaseReceipt_PurchaseOrderID_ReceiptDate','PurchaseOrderID',1,0,0),
    ('PurchaseReceipt','IX_PurchaseReceipt_PurchaseOrderID_ReceiptDate','ReceiptDate',2,1,0),
    ('PurchaseReceipt','IX_PurchaseReceipt_PurchaseOrderID_ReceiptDate','ReceiptStatus',0,0,1),
    ('PurchaseReceiptLine','IX_PurchaseReceiptLine_ModifiedAtUtc','ModifiedAtUtc',1,0,0),
    ('PurchaseReceiptLine','IX_PurchaseReceiptLine_ModifiedAtUtc','PurchaseReceiptLineID',2,0,0),
    ('PurchaseReceiptLine','IX_PurchaseReceiptLine_PurchaseOrderLineID','PurchaseOrderLineID',1,0,0),
    ('PurchaseReceiptLine','IX_PurchaseReceiptLine_PurchaseOrderLineID','AcceptedQuantity',0,0,1),
    ('PurchaseReceiptLine','IX_PurchaseReceiptLine_PurchaseOrderLineID','ReceivedQuantity',0,0,1),
    ('PurchaseReceiptLine','IX_PurchaseReceiptLine_PurchaseOrderLineID','RejectedQuantity',0,0,1);
DECLARE @IXDiff INT = 0;
;WITH ActualIXCols AS (SELECT t.name AS TableName, i.name AS IndexName, c.name AS ColumnName, ic.key_ordinal AS KeyOrdinal, ic.is_descending_key AS IsDesc, ic.is_included_column AS IsInc FROM sys.indexes i JOIN sys.tables t ON i.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id WHERE s.name = 'procurement' AND i.type_desc = 'NONCLUSTERED' AND i.is_unique_constraint = 0),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_IX_COL' AS DiffType, * FROM (SELECT * FROM @ExpectedIXCols EXCEPT SELECT * FROM ActualIXCols) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_IX_COL', * FROM (SELECT * FROM ActualIXCols EXCEPT SELECT * FROM @ExpectedIXCols) a)
SELECT * INTO #IXDiffs FROM Diffs; SELECT @IXDiff = COUNT(*) FROM #IXDiffs; IF @IXDiff > 0 SELECT * FROM #IXDiffs; SET @FailureCount += @IXDiff; DROP TABLE #IXDiffs;

/* 8. Persisted Computed Column Diff */
DECLARE @ExpectedComp TABLE (TableName SYSNAME, ColumnName SYSNAME, IsPersisted BIT, Definition NVARCHAR(MAX));
INSERT INTO @ExpectedComp VALUES
    ('PurchaseOrderLine','GrossLineAmount',1,N'(CONVERT([decimal](19,4),round([OrderedQuantity]*[UnitCost],(4))))'),
    ('PurchaseOrderLine','NetLineTotal',1,N'(CONVERT([decimal](19,4),round([OrderedQuantity]*[UnitCost]-[DiscountAmount],(4))))');
DECLARE @CompDiff INT = 0;
;WITH ActualComp AS (SELECT t.name AS TableName, c.name AS ColumnName, cc.is_persisted AS IsPersisted, cc.definition COLLATE DATABASE_DEFAULT AS Definition FROM sys.computed_columns cc JOIN sys.tables t ON cc.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.columns c ON cc.object_id = c.object_id AND cc.column_id = c.column_id WHERE s.name = 'procurement'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_COMPUTED' AS DiffType, * FROM (SELECT * FROM @ExpectedComp EXCEPT SELECT * FROM ActualComp) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_COMPUTED', * FROM (SELECT * FROM ActualComp EXCEPT SELECT * FROM @ExpectedComp) a)
SELECT * INTO #CompDiffs FROM Diffs; SELECT @CompDiff = COUNT(*) FROM #CompDiffs; IF @CompDiff > 0 SELECT * FROM #CompDiffs; SET @FailureCount += @CompDiff; DROP TABLE #CompDiffs;

/* 9. Reconciliation View Output-Column Contract Diff */
DECLARE @ExpectedViewCols TABLE (ColId INT, ColumnName SYSNAME, TypeName SYSNAME);
INSERT INTO @ExpectedViewCols VALUES
    (1,'PurchaseOrderID','bigint'),
    (2,'PurchaseOrderNumber','varchar'),
    (3,'OrderStatus','varchar'),
    (4,'IsDeleted','bit'),
    (5,'LineCount','bigint'),
    (6,'HeaderSubTotalAmount','decimal'),
    (7,'LineSubTotalAmount','decimal'),
    (8,'SubTotalVariance','decimal'),
    (9,'HeaderDiscountTotalAmount','decimal'),
    (10,'LineDiscountTotalAmount','decimal'),
    (11,'DiscountVariance','decimal'),
    (12,'TaxTotalAmount','decimal'),
    (13,'HeaderOrderTotalAmount','decimal'),
    (14,'ExpectedOrderTotalAmount','decimal'),
    (15,'OrderTotalVariance','decimal'),
    (16,'IsFinancialReconciled','bit'),
    (17,'ReceiptCount','bigint'),
    (18,'TotalOrderedQty','decimal'),
    (19,'TotalReceivedQty','decimal'),
    (20,'TotalAcceptedQty','decimal'),
    (21,'TotalRejectedQty','decimal'),
    (22,'OutstandingQty','decimal'),
    (23,'IsOverAccepted','bit'),
    (24,'DerivedReceiptStatus','varchar');
DECLARE @ViewDiff INT = 0;
;WITH ActualViewCols AS (SELECT c.column_id AS ColId, c.name AS ColumnName, ty.name AS TypeName FROM sys.columns c JOIN sys.views v ON c.object_id = v.object_id JOIN sys.schemas s ON v.schema_id = s.schema_id JOIN sys.types ty ON c.user_type_id = ty.user_type_id WHERE s.name = 'procurement' AND v.name = 'vw_PurchaseOrderReconciliation'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_VIEW_COL' AS DiffType, * FROM (SELECT * FROM @ExpectedViewCols EXCEPT SELECT * FROM ActualViewCols) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_VIEW_COL', * FROM (SELECT * FROM ActualViewCols EXCEPT SELECT * FROM @ExpectedViewCols) a)
SELECT * INTO #ViewDiffs FROM Diffs; SELECT @ViewDiff = COUNT(*) FROM #ViewDiffs; IF @ViewDiff > 0 SELECT * FROM #ViewDiffs; SET @FailureCount += @ViewDiff; DROP TABLE #ViewDiffs;

/* Final Gate */
IF @FailureCount > 0
BEGIN
    DECLARE @ErrMsg NVARCHAR(400) = N'PROCUREMENT SCHEMA VERIFICATION FAILED: ' + CAST(@FailureCount AS NVARCHAR(20)) + N' check/drift issue(s) detected in [' + DB_NAME() + N'].';
    THROW 50030, @ErrMsg, 1;
END;

PRINT N'=== Procurement Schema Verification PASSED (0 drift issues across all 9 checks in ' + DB_NAME() + N') ===';
GO
