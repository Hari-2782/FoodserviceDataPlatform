/*
    Schema Verification Script : verify_inventory_schema.sql
    Target Database            : DE_FOOD_SOURCE_DEV (or DE_FOOD_SOURCE after approved deploy)
    Safety                     : 100% READ-ONLY against user objects (uses local #temp tables only).
    Failure Behaviour          : Calls THROW 50040 when ANY check fails or ANY drift exists,
                                 returning a non-zero exit code when executed with sqlcmd -b.
*/

SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;

DECLARE @FailureCount INT = 0;
PRINT N'=== Inventory Schema Verification: ' + DB_NAME() + N' ===';

/* 1. Summary Object Counts */
DECLARE @ExpectedCounts TABLE (CheckName VARCHAR(55), ExpectedCount INT, ActualCount INT);
INSERT INTO @ExpectedCounts (CheckName, ExpectedCount, ActualCount) VALUES
    ('Tables (inventory)', 6, (SELECT COUNT(*) FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'inventory' AND t.name IN ('InventoryLot','InventoryBalance','InventoryTransaction','StockAdjustment','StockTransfer','StockTransferLine'))),
    ('Views (inventory)', 1, (SELECT COUNT(*) FROM sys.views v JOIN sys.schemas s ON v.schema_id = s.schema_id WHERE s.name = 'inventory' AND v.name = 'vw_InventoryReconciliation')),
    ('Stored Procedures (inventory)', 1, (SELECT COUNT(*) FROM sys.procedures p JOIN sys.schemas s ON p.schema_id = s.schema_id WHERE s.name = 'inventory' AND p.name = 'usp_PostPurchaseReceipt')),
    ('Columns (inventory)', 66, (SELECT COUNT(*) FROM sys.columns c JOIN sys.tables t ON c.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'inventory')),
    ('Primary Keys (inventory)', 6, (SELECT COUNT(*) FROM sys.key_constraints kc JOIN sys.tables t ON kc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'inventory' AND kc.type = 'PK')),
    ('Unique Constraints (inventory)', 5, (SELECT COUNT(*) FROM sys.key_constraints kc JOIN sys.tables t ON kc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'inventory' AND kc.type = 'UQ')),
    ('Foreign Keys (inventory)', 10, (SELECT COUNT(*) FROM sys.foreign_keys fk JOIN sys.tables t ON fk.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'inventory')),
    ('CHECK Constraints (inventory)', 25, (SELECT COUNT(*) FROM sys.check_constraints ck JOIN sys.tables t ON ck.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'inventory')),
    ('DEFAULT Constraints (inventory)', 21, (SELECT COUNT(*) FROM sys.default_constraints dc JOIN sys.tables t ON dc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'inventory')),
    ('Nonclustered Indexes (inventory, non-UQ)', 6, (SELECT COUNT(*) FROM sys.indexes i JOIN sys.tables t ON i.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'inventory' AND i.type_desc = 'NONCLUSTERED' AND i.is_unique_constraint = 0));

SELECT CheckName, ExpectedCount, ActualCount, CASE WHEN ExpectedCount = ActualCount THEN 'PASS' ELSE 'FAIL' END AS Status FROM @ExpectedCounts;
SELECT @FailureCount += COUNT(*) FROM @ExpectedCounts WHERE ExpectedCount <> ActualCount;

/* 2. Column-Level Baseline Diff */
DECLARE @ExpectedCols TABLE (TableName SYSNAME, ColumnName SYSNAME, TypeName SYSNAME, MaxLength SMALLINT, [Precision] TINYINT, Scale TINYINT, IsNullable BIT, IsIdentity BIT, IsComputed BIT);
INSERT INTO @ExpectedCols VALUES
    ('InventoryBalance','InventoryLotID','bigint',8,19,0,0,0,0),
    ('InventoryBalance','OnHandQuantity','decimal',9,18,3,0,0,0),
    ('InventoryBalance','ReservedQuantity','decimal',9,18,3,0,0,0),
    ('InventoryBalance','AvailableQuantity','decimal',9,19,3,1,0,1),
    ('InventoryBalance','LastMovementAtUtc','datetime2',7,23,3,1,0,0),
    ('InventoryBalance','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('InventoryBalance','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('InventoryBalance','RowVer','timestamp',8,0,0,0,0,0),
    ('InventoryLot','InventoryLotID','bigint',8,19,0,0,1,0),
    ('InventoryLot','ProductID','int',4,10,0,0,0,0),
    ('InventoryLot','DistributionCentreID','int',4,10,0,0,0,0),
    ('InventoryLot','LotNumber','varchar',80,0,0,0,0,0),
    ('InventoryLot','ExpiryDate','date',3,10,0,1,0,0),
    ('InventoryLot','IsSystemGenerated','bit',1,1,0,0,0,0),
    ('InventoryLot','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('InventoryTransaction','InventoryTransactionID','bigint',8,19,0,0,1,0),
    ('InventoryTransaction','InventoryLotID','bigint',8,19,0,0,0,0),
    ('InventoryTransaction','MovementType','varchar',30,0,0,0,0,0),
    ('InventoryTransaction','QuantityChange','decimal',9,18,3,0,0,0),
    ('InventoryTransaction','SourceDocumentType','varchar',30,0,0,0,0,0),
    ('InventoryTransaction','SourceDocumentID','bigint',8,19,0,0,0,0),
    ('InventoryTransaction','SourceDocumentLineID','bigint',8,19,0,1,0,0),
    ('InventoryTransaction','PostingReference','varchar',120,0,0,0,0,0),
    ('InventoryTransaction','OccurredAtUtc','datetime2',7,23,3,0,0,0),
    ('InventoryTransaction','PostedAtUtc','datetime2',7,23,3,0,0,0),
    ('InventoryTransaction','CreatedBy','nvarchar',256,0,0,0,0,0),
    ('InventoryTransaction','Notes','nvarchar',1000,0,0,1,0,0),
    ('StockAdjustment','StockAdjustmentID','bigint',8,19,0,0,1,0),
    ('StockAdjustment','AdjustmentNumber','varchar',40,0,0,0,0,0),
    ('StockAdjustment','InventoryLotID','bigint',8,19,0,0,0,0),
    ('StockAdjustment','AdjustmentQuantity','decimal',9,18,3,0,0,0),
    ('StockAdjustment','ReasonCode','varchar',30,0,0,0,0,0),
    ('StockAdjustment','ReasonDescription','nvarchar',600,0,0,1,0,0),
    ('StockAdjustment','AdjustmentStatus','varchar',20,0,0,0,0,0),
    ('StockAdjustment','RequestedBy','nvarchar',256,0,0,0,0,0),
    ('StockAdjustment','RequestedAtUtc','datetime2',7,23,3,0,0,0),
    ('StockAdjustment','ApprovedBy','nvarchar',256,0,0,1,0,0),
    ('StockAdjustment','ApprovedAtUtc','datetime2',7,23,3,1,0,0),
    ('StockAdjustment','PostedAtUtc','datetime2',7,23,3,1,0,0),
    ('StockAdjustment','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('StockAdjustment','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('StockAdjustment','RowVer','timestamp',8,0,0,0,0,0),
    ('StockTransfer','StockTransferID','bigint',8,19,0,0,1,0),
    ('StockTransfer','TransferNumber','varchar',40,0,0,0,0,0),
    ('StockTransfer','SourceDistributionCentreID','int',4,10,0,0,0,0),
    ('StockTransfer','DestinationDistributionCentreID','int',4,10,0,0,0,0),
    ('StockTransfer','TransferStatus','varchar',20,0,0,0,0,0),
    ('StockTransfer','RequestedDate','date',3,10,0,0,0,0),
    ('StockTransfer','ExpectedReceiptDate','date',3,10,0,1,0,0),
    ('StockTransfer','DispatchedAtUtc','datetime2',7,23,3,1,0,0),
    ('StockTransfer','ReceivedAtUtc','datetime2',7,23,3,1,0,0),
    ('StockTransfer','RequestedBy','nvarchar',256,0,0,0,0,0),
    ('StockTransfer','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('StockTransfer','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('StockTransfer','RowVer','timestamp',8,0,0,0,0,0),
    ('StockTransferLine','StockTransferLineID','bigint',8,19,0,0,1,0),
    ('StockTransferLine','StockTransferID','bigint',8,19,0,0,0,0),
    ('StockTransferLine','LineNumber','int',4,10,0,0,0,0),
    ('StockTransferLine','SourceInventoryLotID','bigint',8,19,0,0,0,0),
    ('StockTransferLine','DestinationInventoryLotID','bigint',8,19,0,1,0,0),
    ('StockTransferLine','RequestedQuantity','decimal',9,18,3,0,0,0),
    ('StockTransferLine','ShippedQuantity','decimal',9,18,3,0,0,0),
    ('StockTransferLine','ReceivedQuantity','decimal',9,18,3,0,0,0),
    ('StockTransferLine','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('StockTransferLine','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('StockTransferLine','RowVer','timestamp',8,0,0,0,0,0);
DECLARE @ColDiff INT = 0;
;WITH ActualCols AS (SELECT t.name AS TableName, c.name AS ColumnName, ty.name AS TypeName, c.max_length AS MaxLength, c.precision AS [Precision], c.scale AS Scale, c.is_nullable AS IsNullable, c.is_identity AS IsIdentity, c.is_computed AS IsComputed FROM sys.columns c JOIN sys.tables t ON c.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.types ty ON c.user_type_id = ty.user_type_id WHERE s.name = 'inventory'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_COL' AS DiffType, * FROM (SELECT * FROM @ExpectedCols EXCEPT SELECT * FROM ActualCols) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_COL', * FROM (SELECT * FROM ActualCols EXCEPT SELECT * FROM @ExpectedCols) a)
SELECT * INTO #ColDiffs FROM Diffs; SELECT @ColDiff = COUNT(*) FROM #ColDiffs; IF @ColDiff > 0 SELECT * FROM #ColDiffs; SET @FailureCount += @ColDiff; DROP TABLE #ColDiffs;

/* 3. Primary Key & Unique Constraint Diff */
DECLARE @ExpectedKeys TABLE (TableName SYSNAME, ConstraintName SYSNAME, ConstraintType VARCHAR(2), IndexType VARCHAR(20), KeyOrdinal TINYINT, ColumnName SYSNAME, IsDesc BIT);
INSERT INTO @ExpectedKeys VALUES
    ('InventoryBalance','PK_InventoryBalance','PK','CLUSTERED',1,'InventoryLotID',0),
    ('InventoryLot','PK_InventoryLot','PK','CLUSTERED',1,'InventoryLotID',0),
    ('InventoryLot','UQ_InventoryLot_ProductCentreLot','UQ','NONCLUSTERED',1,'ProductID',0),
    ('InventoryLot','UQ_InventoryLot_ProductCentreLot','UQ','NONCLUSTERED',2,'DistributionCentreID',0),
    ('InventoryLot','UQ_InventoryLot_ProductCentreLot','UQ','NONCLUSTERED',3,'LotNumber',0),
    ('InventoryTransaction','PK_InventoryTransaction','PK','CLUSTERED',1,'InventoryTransactionID',0),
    ('InventoryTransaction','UQ_InventoryTransaction_PostingReference','UQ','NONCLUSTERED',1,'PostingReference',0),
    ('StockAdjustment','PK_StockAdjustment','PK','CLUSTERED',1,'StockAdjustmentID',0),
    ('StockAdjustment','UQ_StockAdjustment_AdjustmentNumber','UQ','NONCLUSTERED',1,'AdjustmentNumber',0),
    ('StockTransfer','PK_StockTransfer','PK','CLUSTERED',1,'StockTransferID',0),
    ('StockTransfer','UQ_StockTransfer_TransferNumber','UQ','NONCLUSTERED',1,'TransferNumber',0),
    ('StockTransferLine','PK_StockTransferLine','PK','CLUSTERED',1,'StockTransferLineID',0),
    ('StockTransferLine','UQ_StockTransferLine_TransferLine','UQ','NONCLUSTERED',1,'StockTransferID',0),
    ('StockTransferLine','UQ_StockTransferLine_TransferLine','UQ','NONCLUSTERED',2,'LineNumber',0);
DECLARE @KeyDiff INT = 0;
;WITH ActualKeys AS (SELECT t.name AS TableName, kc.name AS ConstraintName, kc.type COLLATE DATABASE_DEFAULT AS ConstraintType, i.type_desc COLLATE DATABASE_DEFAULT AS IndexType, ic.key_ordinal AS KeyOrdinal, c.name AS ColumnName, ic.is_descending_key AS IsDesc FROM sys.key_constraints kc JOIN sys.tables t ON kc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.indexes i ON kc.parent_object_id = i.object_id AND kc.unique_index_id = i.index_id JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id WHERE s.name = 'inventory'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_KEY' AS DiffType, * FROM (SELECT * FROM @ExpectedKeys EXCEPT SELECT * FROM ActualKeys) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_KEY', * FROM (SELECT * FROM ActualKeys EXCEPT SELECT * FROM @ExpectedKeys) a)
SELECT * INTO #KeyDiffs FROM Diffs; SELECT @KeyDiff = COUNT(*) FROM #KeyDiffs; IF @KeyDiff > 0 SELECT * FROM #KeyDiffs; SET @FailureCount += @KeyDiff; DROP TABLE #KeyDiffs;

/* 4. Foreign Key Diff & Trust Check */
DECLARE @ExpectedFKs TABLE (FKName SYSNAME, ChildTable SYSNAME, ChildColumn SYSNAME, ParentSchema SYSNAME, ParentTable SYSNAME, ParentColumn SYSNAME, ColOrd INT, OnDelete VARCHAR(30), OnUpdate VARCHAR(30), IsDisabled BIT, IsNotTrusted BIT);
INSERT INTO @ExpectedFKs VALUES
    ('FK_InventoryBalance_InventoryLot','InventoryBalance','InventoryLotID','inventory','InventoryLot','InventoryLotID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_InventoryLot_DistributionCentre','InventoryLot','DistributionCentreID','core','DistributionCentre','DistributionCentreID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_InventoryLot_Product','InventoryLot','ProductID','core','Product','ProductID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_InventoryTransaction_InventoryLot','InventoryTransaction','InventoryLotID','inventory','InventoryLot','InventoryLotID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_StockAdjustment_InventoryLot','StockAdjustment','InventoryLotID','inventory','InventoryLot','InventoryLotID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_StockTransfer_DestinationCentre','StockTransfer','DestinationDistributionCentreID','core','DistributionCentre','DistributionCentreID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_StockTransfer_SourceCentre','StockTransfer','SourceDistributionCentreID','core','DistributionCentre','DistributionCentreID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_StockTransferLine_DestinationLot','StockTransferLine','DestinationInventoryLotID','inventory','InventoryLot','InventoryLotID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_StockTransferLine_SourceLot','StockTransferLine','SourceInventoryLotID','inventory','InventoryLot','InventoryLotID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_StockTransferLine_StockTransfer','StockTransferLine','StockTransferID','inventory','StockTransfer','StockTransferID',1,'NO_ACTION','NO_ACTION',0,0);
DECLARE @FKDiff INT = 0;
;WITH ActualFKs AS (SELECT fk.name AS FKName, pt.name AS ChildTable, pc.name AS ChildColumn, rs.name AS ParentSchema, rt.name AS ParentTable, rc.name AS ParentColumn, fkc.constraint_column_id AS ColOrd, fk.delete_referential_action_desc COLLATE DATABASE_DEFAULT AS OnDelete, fk.update_referential_action_desc COLLATE DATABASE_DEFAULT AS OnUpdate, fk.is_disabled AS IsDisabled, fk.is_not_trusted AS IsNotTrusted FROM sys.foreign_keys fk JOIN sys.foreign_key_columns fkc ON fk.object_id = fkc.constraint_object_id JOIN sys.tables pt ON fkc.parent_object_id = pt.object_id JOIN sys.schemas ps ON pt.schema_id = ps.schema_id JOIN sys.columns pc ON fkc.parent_object_id = pc.object_id AND fkc.parent_column_id = pc.column_id JOIN sys.tables rt ON fkc.referenced_object_id = rt.object_id JOIN sys.schemas rs ON rt.schema_id = rs.schema_id JOIN sys.columns rc ON fkc.referenced_object_id = rc.object_id AND fkc.referenced_column_id = rc.column_id WHERE ps.name = 'inventory'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_FK' AS DiffType, * FROM (SELECT * FROM @ExpectedFKs EXCEPT SELECT * FROM ActualFKs) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_FK', * FROM (SELECT * FROM ActualFKs EXCEPT SELECT * FROM @ExpectedFKs) a)
SELECT * INTO #FKDiffs FROM Diffs; SELECT @FKDiff = COUNT(*) FROM #FKDiffs; IF @FKDiff > 0 SELECT * FROM #FKDiffs; SET @FailureCount += @FKDiff; DROP TABLE #FKDiffs;

/* 5. CHECK Constraint Exact-Definition Diff & Trust Check */
DECLARE @ExpectedChecks TABLE (TableName SYSNAME, CheckName SYSNAME, Definition NVARCHAR(MAX), IsDisabled BIT, IsNotTrusted BIT);
INSERT INTO @ExpectedChecks VALUES
    ('InventoryBalance','CK_InventoryBalance_OnHand_NonNegative',N'([OnHandQuantity]>=(0))',0,0),
    ('InventoryBalance','CK_InventoryBalance_Reserved_NonNegative',N'([ReservedQuantity]>=(0))',0,0),
    ('InventoryBalance','CK_InventoryBalance_Reserved_NotAboveOnHand',N'([ReservedQuantity]<=[OnHandQuantity])',0,0),
    ('InventoryLot','CK_InventoryLot_LotNumber_NotBlank',N'(len(ltrim(rtrim([LotNumber])))>(0))',0,0),
    ('InventoryTransaction','CK_InventoryTransaction_MovementSign',N'(([MovementType]=''TransferReceipt'' OR [MovementType]=''AdjustmentIncrease'' OR [MovementType]=''Receipt'') AND [QuantityChange]>(0) OR ([MovementType]=''TransferDispatch'' OR [MovementType]=''AdjustmentDecrease'' OR [MovementType]=''SalesFulfilment'') AND [QuantityChange]<(0))',0,0),
    ('InventoryTransaction','CK_InventoryTransaction_MovementType',N'([MovementType]=''TransferReceipt'' OR [MovementType]=''TransferDispatch'' OR [MovementType]=''AdjustmentDecrease'' OR [MovementType]=''AdjustmentIncrease'' OR [MovementType]=''SalesFulfilment'' OR [MovementType]=''Receipt'')',0,0),
    ('InventoryTransaction','CK_InventoryTransaction_PostingReference',N'(len(ltrim(rtrim([PostingReference])))>(0))',0,0),
    ('InventoryTransaction','CK_InventoryTransaction_QuantityNonZero',N'([QuantityChange]<>(0))',0,0),
    ('InventoryTransaction','CK_InventoryTransaction_SourceDocumentType',N'([SourceDocumentType]=''StockTransfer'' OR [SourceDocumentType]=''StockAdjustment'' OR [SourceDocumentType]=''SalesOrder'' OR [SourceDocumentType]=''PurchaseReceipt'')',0,0),
    ('InventoryTransaction','CK_InventoryTransaction_SourceLine',N'([SourceDocumentID]>(0) AND ([SourceDocumentLineID] IS NULL OR [SourceDocumentLineID]>(0)))',0,0),
    ('StockAdjustment','CK_StockAdjustment_ApprovalFields',N'(([AdjustmentStatus]=''Posted'' OR [AdjustmentStatus]=''Approved'') AND [ApprovedBy] IS NOT NULL AND [ApprovedAtUtc] IS NOT NULL OR NOT ([AdjustmentStatus]=''Posted'' OR [AdjustmentStatus]=''Approved''))',0,0),
    ('StockAdjustment','CK_StockAdjustment_PostedAt',N'([AdjustmentStatus]=''Posted'' AND [PostedAtUtc] IS NOT NULL OR [AdjustmentStatus]<>''Posted'' AND [PostedAtUtc] IS NULL)',0,0),
    ('StockAdjustment','CK_StockAdjustment_QuantityNonZero',N'([AdjustmentQuantity]<>(0))',0,0),
    ('StockAdjustment','CK_StockAdjustment_ReasonCode',N'(len(ltrim(rtrim([ReasonCode])))>(0))',0,0),
    ('StockAdjustment','CK_StockAdjustment_Status',N'([AdjustmentStatus]=''Cancelled'' OR [AdjustmentStatus]=''Posted'' OR [AdjustmentStatus]=''Rejected'' OR [AdjustmentStatus]=''Approved'' OR [AdjustmentStatus]=''Submitted'' OR [AdjustmentStatus]=''Draft'')',0,0),
    ('StockTransfer','CK_StockTransfer_DifferentCentres',N'([SourceDistributionCentreID]<>[DestinationDistributionCentreID])',0,0),
    ('StockTransfer','CK_StockTransfer_DispatchDate',N'(([TransferStatus]=''Received'' OR [TransferStatus]=''PartiallyReceived'' OR [TransferStatus]=''InTransit'') AND [DispatchedAtUtc] IS NOT NULL OR NOT ([TransferStatus]=''Received'' OR [TransferStatus]=''PartiallyReceived'' OR [TransferStatus]=''InTransit''))',0,0),
    ('StockTransfer','CK_StockTransfer_ExpectedDate',N'([ExpectedReceiptDate] IS NULL OR [ExpectedReceiptDate]>=[RequestedDate])',0,0),
    ('StockTransfer','CK_StockTransfer_ReceiptDate',N'([TransferStatus]=''Received'' AND [ReceivedAtUtc] IS NOT NULL OR [TransferStatus]<>''Received'' AND [ReceivedAtUtc] IS NULL)',0,0),
    ('StockTransfer','CK_StockTransfer_Status',N'([TransferStatus]=''Cancelled'' OR [TransferStatus]=''Received'' OR [TransferStatus]=''PartiallyReceived'' OR [TransferStatus]=''InTransit'' OR [TransferStatus]=''Approved'' OR [TransferStatus]=''Draft'')',0,0),
    ('StockTransferLine','CK_StockTransferLine_DestinationLotOnReceipt',N'([ReceivedQuantity]=(0) OR [DestinationInventoryLotID] IS NOT NULL)',0,0),
    ('StockTransferLine','CK_StockTransferLine_LineNumber',N'([LineNumber]>(0))',0,0),
    ('StockTransferLine','CK_StockTransferLine_ReceivedQuantity',N'([ReceivedQuantity]>=(0) AND [ReceivedQuantity]<=[ShippedQuantity])',0,0),
    ('StockTransferLine','CK_StockTransferLine_RequestedQuantity',N'([RequestedQuantity]>(0))',0,0),
    ('StockTransferLine','CK_StockTransferLine_ShippedQuantity',N'([ShippedQuantity]>=(0) AND [ShippedQuantity]<=[RequestedQuantity])',0,0);
DECLARE @CheckDiff INT = 0;
;WITH ActualChecks AS (SELECT t.name AS TableName, ck.name AS CheckName, ck.definition COLLATE DATABASE_DEFAULT AS Definition, ck.is_disabled AS IsDisabled, ck.is_not_trusted AS IsNotTrusted FROM sys.check_constraints ck JOIN sys.tables t ON ck.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = 'inventory'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_CHECK' AS DiffType, * FROM (SELECT * FROM @ExpectedChecks EXCEPT SELECT * FROM ActualChecks) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_CHECK', * FROM (SELECT * FROM ActualChecks EXCEPT SELECT * FROM @ExpectedChecks) a)
SELECT * INTO #CheckDiffs FROM Diffs; SELECT @CheckDiff = COUNT(*) FROM #CheckDiffs; IF @CheckDiff > 0 SELECT * FROM #CheckDiffs; SET @FailureCount += @CheckDiff; DROP TABLE #CheckDiffs;

/* 6. DEFAULT Constraint Exact-Definition Diff */
DECLARE @ExpectedDefaults TABLE (TableName SYSNAME, ColumnName SYSNAME, DefaultName SYSNAME, Definition NVARCHAR(MAX));
INSERT INTO @ExpectedDefaults VALUES
    ('InventoryBalance','CreatedAtUtc','DF_InventoryBalance_CreatedAtUtc',N'(sysutcdatetime())'),
    ('InventoryBalance','ModifiedAtUtc','DF_InventoryBalance_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('InventoryBalance','OnHandQuantity','DF_InventoryBalance_OnHandQuantity',N'((0))'),
    ('InventoryBalance','ReservedQuantity','DF_InventoryBalance_ReservedQuantity',N'((0))'),
    ('InventoryLot','CreatedAtUtc','DF_InventoryLot_CreatedAtUtc',N'(sysutcdatetime())'),
    ('InventoryLot','IsSystemGenerated','DF_InventoryLot_IsSystemGenerated',N'((0))'),
    ('InventoryTransaction','CreatedBy','DF_InventoryTransaction_CreatedBy',N'(original_login())'),
    ('InventoryTransaction','PostedAtUtc','DF_InventoryTransaction_PostedAtUtc',N'(sysutcdatetime())'),
    ('StockAdjustment','AdjustmentStatus','DF_StockAdjustment_AdjustmentStatus',N'(''Draft'')'),
    ('StockAdjustment','CreatedAtUtc','DF_StockAdjustment_CreatedAtUtc',N'(sysutcdatetime())'),
    ('StockAdjustment','ModifiedAtUtc','DF_StockAdjustment_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('StockAdjustment','RequestedAtUtc','DF_StockAdjustment_RequestedAtUtc',N'(sysutcdatetime())'),
    ('StockAdjustment','RequestedBy','DF_StockAdjustment_RequestedBy',N'(original_login())'),
    ('StockTransfer','CreatedAtUtc','DF_StockTransfer_CreatedAtUtc',N'(sysutcdatetime())'),
    ('StockTransfer','ModifiedAtUtc','DF_StockTransfer_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('StockTransfer','RequestedBy','DF_StockTransfer_RequestedBy',N'(original_login())'),
    ('StockTransfer','TransferStatus','DF_StockTransfer_TransferStatus',N'(''Draft'')'),
    ('StockTransferLine','CreatedAtUtc','DF_StockTransferLine_CreatedAtUtc',N'(sysutcdatetime())'),
    ('StockTransferLine','ModifiedAtUtc','DF_StockTransferLine_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('StockTransferLine','ReceivedQuantity','DF_StockTransferLine_ReceivedQuantity',N'((0))'),
    ('StockTransferLine','ShippedQuantity','DF_StockTransferLine_ShippedQuantity',N'((0))');
DECLARE @DefaultDiff INT = 0;
;WITH ActualDefaults AS (SELECT t.name AS TableName, c.name AS ColumnName, dc.name AS DefaultName, dc.definition COLLATE DATABASE_DEFAULT AS Definition FROM sys.default_constraints dc JOIN sys.tables t ON dc.parent_object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.columns c ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id WHERE s.name = 'inventory'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_DEFAULT' AS DiffType, * FROM (SELECT * FROM @ExpectedDefaults EXCEPT SELECT * FROM ActualDefaults) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_DEFAULT', * FROM (SELECT * FROM ActualDefaults EXCEPT SELECT * FROM @ExpectedDefaults) a)
SELECT * INTO #DefaultDiffs FROM Diffs; SELECT @DefaultDiff = COUNT(*) FROM #DefaultDiffs; IF @DefaultDiff > 0 SELECT * FROM #DefaultDiffs; SET @FailureCount += @DefaultDiff; DROP TABLE #DefaultDiffs;

/* 7. Nonclustered Index Key, Direction & Included-Column Diff */
DECLARE @ExpectedIXCols TABLE (TableName SYSNAME, IndexName SYSNAME, ColumnName SYSNAME, KeyOrdinal TINYINT, IsDesc BIT, IsInc BIT);
INSERT INTO @ExpectedIXCols VALUES
    ('InventoryLot','IX_InventoryLot_CentreProductExpiry','DistributionCentreID',1,0,0),
    ('InventoryLot','IX_InventoryLot_CentreProductExpiry','ProductID',2,0,0),
    ('InventoryLot','IX_InventoryLot_CentreProductExpiry','ExpiryDate',3,0,0),
    ('InventoryLot','IX_InventoryLot_CentreProductExpiry','IsSystemGenerated',0,0,1),
    ('InventoryLot','IX_InventoryLot_CentreProductExpiry','LotNumber',0,0,1),
    ('InventoryTransaction','IX_InventoryTransaction_LotPostedAt','InventoryLotID',1,0,0),
    ('InventoryTransaction','IX_InventoryTransaction_LotPostedAt','PostedAtUtc',2,0,0),
    ('InventoryTransaction','IX_InventoryTransaction_LotPostedAt','MovementType',0,0,1),
    ('InventoryTransaction','IX_InventoryTransaction_LotPostedAt','QuantityChange',0,0,1),
    ('InventoryTransaction','IX_InventoryTransaction_LotPostedAt','SourceDocumentID',0,0,1),
    ('InventoryTransaction','IX_InventoryTransaction_LotPostedAt','SourceDocumentLineID',0,0,1),
    ('InventoryTransaction','IX_InventoryTransaction_LotPostedAt','SourceDocumentType',0,0,1),
    ('InventoryTransaction','IX_InventoryTransaction_SourceDocument','SourceDocumentType',1,0,0),
    ('InventoryTransaction','IX_InventoryTransaction_SourceDocument','SourceDocumentID',2,0,0),
    ('InventoryTransaction','IX_InventoryTransaction_SourceDocument','SourceDocumentLineID',3,0,0),
    ('StockAdjustment','IX_StockAdjustment_StatusRequestedAt','AdjustmentStatus',1,0,0),
    ('StockAdjustment','IX_StockAdjustment_StatusRequestedAt','RequestedAtUtc',2,0,0),
    ('StockAdjustment','IX_StockAdjustment_StatusRequestedAt','AdjustmentQuantity',0,0,1),
    ('StockAdjustment','IX_StockAdjustment_StatusRequestedAt','InventoryLotID',0,0,1),
    ('StockAdjustment','IX_StockAdjustment_StatusRequestedAt','ReasonCode',0,0,1),
    ('StockTransfer','IX_StockTransfer_StatusRequestedDate','TransferStatus',1,0,0),
    ('StockTransfer','IX_StockTransfer_StatusRequestedDate','RequestedDate',2,0,0),
    ('StockTransfer','IX_StockTransfer_StatusRequestedDate','DestinationDistributionCentreID',0,0,1),
    ('StockTransfer','IX_StockTransfer_StatusRequestedDate','SourceDistributionCentreID',0,0,1),
    ('StockTransferLine','IX_StockTransferLine_SourceLot','SourceInventoryLotID',1,0,0),
    ('StockTransferLine','IX_StockTransferLine_SourceLot','ReceivedQuantity',0,0,1),
    ('StockTransferLine','IX_StockTransferLine_SourceLot','RequestedQuantity',0,0,1),
    ('StockTransferLine','IX_StockTransferLine_SourceLot','ShippedQuantity',0,0,1),
    ('StockTransferLine','IX_StockTransferLine_SourceLot','StockTransferID',0,0,1);
DECLARE @IXDiff INT = 0;
;WITH ActualIXCols AS (SELECT t.name AS TableName, i.name AS IndexName, c.name AS ColumnName, ic.key_ordinal AS KeyOrdinal, ic.is_descending_key AS IsDesc, ic.is_included_column AS IsInc FROM sys.indexes i JOIN sys.tables t ON i.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id WHERE s.name = 'inventory' AND i.type_desc = 'NONCLUSTERED' AND i.is_unique_constraint = 0),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_IX_COL' AS DiffType, * FROM (SELECT * FROM @ExpectedIXCols EXCEPT SELECT * FROM ActualIXCols) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_IX_COL', * FROM (SELECT * FROM ActualIXCols EXCEPT SELECT * FROM @ExpectedIXCols) a)
SELECT * INTO #IXDiffs FROM Diffs; SELECT @IXDiff = COUNT(*) FROM #IXDiffs; IF @IXDiff > 0 SELECT * FROM #IXDiffs; SET @FailureCount += @IXDiff; DROP TABLE #IXDiffs;

/* 8. Persisted Computed Column Diff */
DECLARE @ExpectedComp TABLE (TableName SYSNAME, ColumnName SYSNAME, IsPersisted BIT, Definition NVARCHAR(MAX));
INSERT INTO @ExpectedComp VALUES
    ('InventoryBalance','AvailableQuantity',1,N'([OnHandQuantity]-[ReservedQuantity])');
DECLARE @CompDiff INT = 0;
;WITH ActualComp AS (SELECT t.name AS TableName, c.name AS ColumnName, cc.is_persisted AS IsPersisted, cc.definition COLLATE DATABASE_DEFAULT AS Definition FROM sys.computed_columns cc JOIN sys.tables t ON cc.object_id = t.object_id JOIN sys.schemas s ON t.schema_id = s.schema_id JOIN sys.columns c ON cc.object_id = c.object_id AND cc.column_id = c.column_id WHERE s.name = 'inventory'),
Diffs AS (SELECT 'MISSING_OR_MISMATCHED_COMPUTED' AS DiffType, * FROM (SELECT * FROM @ExpectedComp EXCEPT SELECT * FROM ActualComp) e UNION ALL SELECT 'EXTRA_OR_MISMATCHED_COMPUTED', * FROM (SELECT * FROM ActualComp EXCEPT SELECT * FROM @ExpectedComp) a)
SELECT * INTO #CompDiffs FROM Diffs; SELECT @CompDiff = COUNT(*) FROM #CompDiffs; IF @CompDiff > 0 SELECT * FROM #CompDiffs; SET @FailureCount += @CompDiff; DROP TABLE #CompDiffs;

/* 9. Stored Procedure Existence & Reconciliation View Contract */
IF OBJECT_ID(N'inventory.usp_PostPurchaseReceipt', N'P') IS NULL
BEGIN
    SELECT 'MISSING_PROC' AS DiffType, 'inventory.usp_PostPurchaseReceipt' AS ObjectName;
    SET @FailureCount += 1;
END;

IF OBJECT_ID(N'inventory.vw_InventoryReconciliation', N'V') IS NULL
BEGIN
    SELECT 'MISSING_VIEW' AS DiffType, 'inventory.vw_InventoryReconciliation' AS ObjectName;
    SET @FailureCount += 1;
END;

/* Final Gate */
IF @FailureCount > 0
BEGIN
    DECLARE @ErrMsg NVARCHAR(400) = N'INVENTORY SCHEMA VERIFICATION FAILED: ' + CAST(@FailureCount AS NVARCHAR(20)) + N' check/drift issue(s) detected in [' + DB_NAME() + N'].';
    THROW 50040, @ErrMsg, 1;
END;

PRINT N'=== Inventory Schema Verification PASSED (0 drift issues across all 9 checks in ' + DB_NAME() + N') ===';
GO
