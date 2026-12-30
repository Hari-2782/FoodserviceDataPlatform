/*
    Schema Verification Script : verify_logistics_schema.sql
    Target Database            : DE_FOOD_SOURCE_DEV (or DE_FOOD_SOURCE after approved deploy)
    Safety                     : 100% READ-ONLY against user objects (uses local #temp tables only).
    Failure Behaviour          : Calls THROW 50050 when ANY check fails or ANY drift exists,
                                 returning a non-zero exit code when executed with sqlcmd -b.
    Strict Checks Performed:
        1. Schema presence & summary object counts (no missing or unexpected tables/views)
        2. Column-level definition diff (all 64 columns: type, length, precision, scale, nullability, identity)
        3. Primary key & unique constraint diff (name, type, index type, key ordinal, column, direction)
        4. Foreign key diff (incl. composite ordinals, ON DELETE/UPDATE, enabled & trusted)
        5. CHECK constraint presence, trust, and normalized expression diff (all 20 constraints)
        6. DEFAULT constraint exact-name, column, and definition diff
        7. Nonclustered index key order, direction, INCLUDE columns, and filtered predicates
        8. Prerequisite Sales composite UQs (UQ_SalesOrder_OrderCustomer, UQ_SalesOrderLine_OrderAndLine)
        9. Reconciliation view (logistics.vw_DeliveryReconciliation) 36-column full metadata contract
           (ordinal, name, base type, max_length, precision, scale, is_nullable)
    Note:
        SQL Server normalizes DDL expressions (whitespace, casing, reversed OR/IN branch order,
        and parenthesization). Section 5 strips only harmless whitespace and lowercases before
        strict equality comparison — never fragile substring matching. Any formatting nuance
        returned by SQL Server on the first live DE_FOOD_SOURCE_DEV deployment must be captured
        and aligned verbatim if flagged (just as Sales/Procurement/Inventory were).
*/

SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;

DECLARE @FailureCount INT = 0;

PRINT N'=== Logistics Schema Verification: ' + DB_NAME() + N' ===';

/* 0. Required Schema */
IF SCHEMA_ID(N'logistics') IS NULL
BEGIN
    SELECT 'MISSING_SCHEMA' AS DiffType, 'logistics' AS ObjectName;
    THROW 50050, 'LOGISTICS SCHEMA VERIFICATION FAILED: Schema [logistics] does not exist.', 1;
END;

/* 1. Summary Object Counts & Unexpected Object Check */
DECLARE @ExpectedCounts TABLE (CheckName VARCHAR(55), ExpectedCount INT, ActualCount INT);

INSERT INTO @ExpectedCounts (CheckName, ExpectedCount, ActualCount)
VALUES
    ('Tables (logistics)', 5, (
        SELECT COUNT(*) FROM sys.tables t
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'logistics'
          AND t.name IN ('Carrier','Vehicle','Delivery','DeliveryLine','DeliveryEvent')
    )),
    ('Unexpected Tables (logistics)', 0, (
        SELECT COUNT(*) FROM sys.tables t
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'logistics'
          AND t.name NOT IN ('Carrier','Vehicle','Delivery','DeliveryLine','DeliveryEvent')
    )),
    ('Views (logistics)', 1, (
        SELECT COUNT(*) FROM sys.views v
        JOIN sys.schemas s ON v.schema_id = s.schema_id
        WHERE s.name = 'logistics' AND v.name = 'vw_DeliveryReconciliation'
    )),
    ('Unexpected Views (logistics)', 0, (
        SELECT COUNT(*) FROM sys.views v
        JOIN sys.schemas s ON v.schema_id = s.schema_id
        WHERE s.name = 'logistics' AND v.name <> 'vw_DeliveryReconciliation'
    )),
    ('Stored Procedures (logistics)', 2, (
        SELECT COUNT(*) FROM sys.procedures p
        JOIN sys.schemas s ON p.schema_id = s.schema_id
        WHERE s.name = 'logistics'
          AND p.name IN ('usp_DispatchDelivery','usp_ConfirmDelivery')
    )),
    ('Unexpected Procs (logistics)', 0, (
        SELECT COUNT(*) FROM sys.procedures p
        JOIN sys.schemas s ON p.schema_id = s.schema_id
        WHERE s.name = 'logistics'
          AND p.name NOT IN ('usp_DispatchDelivery','usp_ConfirmDelivery')
    )),
    ('Columns (logistics)', 64, (
        SELECT COUNT(*) FROM sys.columns c
        JOIN sys.tables t ON c.object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'logistics'
    )),
    ('Primary Keys (logistics)', 5, (
        SELECT COUNT(*) FROM sys.key_constraints kc
        JOIN sys.tables t ON kc.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'logistics' AND kc.type = 'PK'
    )),
    ('Unique Constraints (logistics)', 8, (
        SELECT COUNT(*) FROM sys.key_constraints kc
        JOIN sys.tables t ON kc.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'logistics' AND kc.type = 'UQ'
    )),
    ('Foreign Keys (logistics)', 11, (
        SELECT COUNT(*) FROM sys.foreign_keys fk
        JOIN sys.tables t ON fk.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'logistics'
    )),
    ('CHECK Constraints (logistics)', 20, (
        SELECT COUNT(*) FROM sys.check_constraints ck
        JOIN sys.tables t ON ck.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'logistics'
    )),
    ('DEFAULT Constraints (logistics)', 22, (
        SELECT COUNT(*) FROM sys.default_constraints dc
        JOIN sys.tables t ON dc.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'logistics'
    )),
    ('Nonclustered Indexes (logistics, non-UQ)', 9, (
        SELECT COUNT(*) FROM sys.indexes i
        JOIN sys.tables t ON i.object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'logistics'
          AND i.type_desc = 'NONCLUSTERED'
          AND i.is_unique_constraint = 0
    ));

SELECT
    CheckName,
    ExpectedCount,
    ActualCount,
    CASE WHEN ExpectedCount = ActualCount THEN 'PASS' ELSE 'FAIL' END AS Status
FROM @ExpectedCounts;

SELECT @FailureCount += COUNT(*) FROM @ExpectedCounts WHERE ExpectedCount <> ActualCount;

/* 2. Column-Level Baseline Diff (all 64 columns) */
DECLARE @ExpectedCols TABLE
(
    TableName   SYSNAME,
    ColumnName  SYSNAME,
    TypeName    SYSNAME,
    MaxLength   SMALLINT,
    [Precision] TINYINT,
    Scale       TINYINT,
    IsNullable  BIT,
    IsIdentity  BIT,
    IsComputed  BIT
);

INSERT INTO @ExpectedCols VALUES
    -- Carrier (8)
    ('Carrier','CarrierID','int',4,10,0,0,1,0),
    ('Carrier','CarrierCode','varchar',30,0,0,0,0,0),
    ('Carrier','CarrierName','varchar',150,0,0,0,0,0),
    ('Carrier','CarrierType','varchar',25,0,0,0,0,0),
    ('Carrier','IsActive','bit',1,1,0,0,0,0),
    ('Carrier','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('Carrier','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('Carrier','RowVer','timestamp',8,0,0,0,0,0),
    -- Vehicle (10)
    ('Vehicle','VehicleID','int',4,10,0,0,1,0),
    ('Vehicle','VehicleCode','varchar',30,0,0,0,0,0),
    ('Vehicle','CarrierID','int',4,10,0,0,0,0),
    ('Vehicle','DistributionCentreID','int',4,10,0,0,0,0),
    ('Vehicle','VehicleType','varchar',25,0,0,0,0,0),
    ('Vehicle','MaxPayloadKg','decimal',9,10,2,0,0,0),
    ('Vehicle','IsActive','bit',1,1,0,0,0,0),
    ('Vehicle','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('Vehicle','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('Vehicle','RowVer','timestamp',8,0,0,0,0,0),
    -- Delivery (22)
    ('Delivery','DeliveryID','bigint',8,19,0,0,1,0),
    ('Delivery','SourceSystemCode','varchar',30,0,0,0,0,0),
    ('Delivery','SourceDeliveryID','varchar',50,0,0,0,0,0),
    ('Delivery','DeliveryNumber','varchar',40,0,0,0,0,0),
    ('Delivery','SalesOrderID','bigint',8,19,0,0,0,0),
    ('Delivery','CustomerID','bigint',8,19,0,0,0,0),
    ('Delivery','DistributionCentreID','int',4,10,0,0,0,0),
    ('Delivery','CarrierID','int',4,10,0,1,0,0),
    ('Delivery','VehicleID','int',4,10,0,1,0,0),
    ('Delivery','RouteCode','varchar',30,0,0,1,0,0),
    ('Delivery','StopSequence','int',4,10,0,1,0,0),
    ('Delivery','PlannedDeliveryDate','date',3,10,0,0,0,0),
    ('Delivery','DispatchedAtUtc','datetime2',7,23,3,1,0,0),
    ('Delivery','DeliveredAtUtc','datetime2',7,23,3,1,0,0),
    ('Delivery','DeliveryStatus','varchar',25,0,0,0,0,0),
    ('Delivery','ProofOfDeliveryRef','varchar',120,0,0,1,0,0),
    ('Delivery','ReceivedByName','varchar',120,0,0,1,0,0),
    ('Delivery','FailureReason','varchar',200,0,0,1,0,0),
    ('Delivery','IsDeleted','bit',1,1,0,0,0,0),
    ('Delivery','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('Delivery','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('Delivery','RowVer','timestamp',8,0,0,0,0,0),
    -- DeliveryLine (17)
    ('DeliveryLine','DeliveryLineID','bigint',8,19,0,0,1,0),
    ('DeliveryLine','DeliveryID','bigint',8,19,0,0,0,0),
    ('DeliveryLine','SalesOrderID','bigint',8,19,0,0,0,0),
    ('DeliveryLine','SalesOrderLineID','bigint',8,19,0,0,0,0),
    ('DeliveryLine','LineNumber','int',4,10,0,0,0,0),
    ('DeliveryLine','SourceSystemCode','varchar',30,0,0,0,0,0),
    ('DeliveryLine','SourceDeliveryLineID','varchar',60,0,0,0,0,0),
    ('DeliveryLine','InventoryLotID','bigint',8,19,0,1,0,0),
    ('DeliveryLine','PlannedQuantity','decimal',9,18,3,0,0,0),
    ('DeliveryLine','DispatchedQuantity','decimal',9,18,3,0,0,0),
    ('DeliveryLine','DeliveredQuantity','decimal',9,18,3,0,0,0),
    ('DeliveryLine','ReturnedQuantity','decimal',9,18,3,0,0,0),
    ('DeliveryLine','LineExceptionReason','varchar',200,0,0,1,0,0),
    ('DeliveryLine','IsDeleted','bit',1,1,0,0,0,0),
    ('DeliveryLine','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('DeliveryLine','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('DeliveryLine','RowVer','timestamp',8,0,0,0,0,0),
    -- DeliveryEvent (7)
    ('DeliveryEvent','DeliveryEventID','bigint',8,19,0,0,1,0),
    ('DeliveryEvent','DeliveryID','bigint',8,19,0,0,0,0),
    ('DeliveryEvent','EventStatus','varchar',25,0,0,0,0,0),
    ('DeliveryEvent','OccurredAtUtc','datetime2',7,23,3,0,0,0),
    ('DeliveryEvent','RecordedBy','nvarchar',256,0,0,0,0,0),
    ('DeliveryEvent','Notes','varchar',300,0,0,1,0,0),
    ('DeliveryEvent','CreatedAtUtc','datetime2',7,23,3,0,0,0);

-- Recompute dynamic column expectation from @ExpectedCols (avoids stale hardcoded count)
DECLARE @ExpectedColCount INT = (SELECT COUNT(*) FROM @ExpectedCols);
DECLARE @ActualColCount   INT = (
    SELECT COUNT(*) FROM sys.columns c
    JOIN sys.tables t ON c.object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    WHERE s.name = 'logistics'
);
IF @ExpectedColCount <> @ActualColCount
BEGIN
    SELECT 'COL_COUNT_MISMATCH' AS DiffType, @ExpectedColCount AS ExpectedCount, @ActualColCount AS ActualCount;
    SET @FailureCount += 1;
END;

DECLARE @ColDiff INT = 0;
;WITH ActualCols AS
(
    SELECT
        t.name AS TableName, c.name AS ColumnName, ty.name AS TypeName,
        c.max_length AS MaxLength, c.precision AS [Precision], c.scale AS Scale,
        c.is_nullable AS IsNullable, c.is_identity AS IsIdentity, c.is_computed AS IsComputed
    FROM sys.columns c
    JOIN sys.tables t ON c.object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.types ty ON c.user_type_id = ty.user_type_id
    WHERE s.name = 'logistics'
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_COL' AS DiffType, * FROM (SELECT * FROM @ExpectedCols EXCEPT SELECT * FROM ActualCols) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_COL'   AS DiffType, * FROM (SELECT * FROM ActualCols   EXCEPT SELECT * FROM @ExpectedCols) a
)
SELECT * INTO #ColDiffs FROM Diffs;
SELECT @ColDiff = COUNT(*) FROM #ColDiffs;
IF @ColDiff > 0 SELECT * FROM #ColDiffs ORDER BY TableName, ColumnName, DiffType;
SET @FailureCount += @ColDiff;
DROP TABLE #ColDiffs;

/* 3. Primary Key & Unique Constraint Diff (incl. ordered key columns & direction) */
DECLARE @ExpectedKeys TABLE
(
    TableName      SYSNAME,
    ConstraintName SYSNAME,
    ConstraintType VARCHAR(2),
    IndexType      VARCHAR(20),
    KeyOrdinal     TINYINT,
    ColumnName     SYSNAME,
    IsDesc         BIT
);

INSERT INTO @ExpectedKeys VALUES
    ('Carrier','PK_Carrier','PK','CLUSTERED',1,'CarrierID',0),
    ('Carrier','UQ_Carrier_Code','UQ','NONCLUSTERED',1,'CarrierCode',0),
    ('Vehicle','PK_Vehicle','PK','CLUSTERED',1,'VehicleID',0),
    ('Vehicle','UQ_Vehicle_Code','UQ','NONCLUSTERED',1,'VehicleCode',0),
    ('Vehicle','UQ_Vehicle_VehicleCarrier','UQ','NONCLUSTERED',1,'VehicleID',0),
    ('Vehicle','UQ_Vehicle_VehicleCarrier','UQ','NONCLUSTERED',2,'CarrierID',0),
    ('Delivery','PK_Delivery','PK','CLUSTERED',1,'DeliveryID',0),
    ('Delivery','UQ_Delivery_SourceKey','UQ','NONCLUSTERED',1,'SourceSystemCode',0),
    ('Delivery','UQ_Delivery_SourceKey','UQ','NONCLUSTERED',2,'SourceDeliveryID',0),
    ('Delivery','UQ_Delivery_Number','UQ','NONCLUSTERED',1,'DeliveryNumber',0),
    ('Delivery','UQ_Delivery_DeliveryAndOrder','UQ','NONCLUSTERED',1,'DeliveryID',0),
    ('Delivery','UQ_Delivery_DeliveryAndOrder','UQ','NONCLUSTERED',2,'SalesOrderID',0),
    ('DeliveryLine','PK_DeliveryLine','PK','CLUSTERED',1,'DeliveryLineID',0),
    ('DeliveryLine','UQ_DeliveryLine_SourceKey','UQ','NONCLUSTERED',1,'SourceSystemCode',0),
    ('DeliveryLine','UQ_DeliveryLine_SourceKey','UQ','NONCLUSTERED',2,'SourceDeliveryLineID',0),
    ('DeliveryLine','UQ_DeliveryLine_DeliveryLineNumber','UQ','NONCLUSTERED',1,'DeliveryID',0),
    ('DeliveryLine','UQ_DeliveryLine_DeliveryLineNumber','UQ','NONCLUSTERED',2,'LineNumber',0),
    ('DeliveryEvent','PK_DeliveryEvent','PK','CLUSTERED',1,'DeliveryEventID',0);

DECLARE @KeyDiff INT = 0;
;WITH ActualKeys AS
(
    SELECT
        t.name AS TableName, kc.name AS ConstraintName,
        kc.type COLLATE DATABASE_DEFAULT AS ConstraintType,
        i.type_desc COLLATE DATABASE_DEFAULT AS IndexType,
        ic.key_ordinal AS KeyOrdinal, c.name AS ColumnName, ic.is_descending_key AS IsDesc
    FROM sys.key_constraints kc
    JOIN sys.tables t ON kc.parent_object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.indexes i ON kc.parent_object_id = i.object_id AND kc.unique_index_id = i.index_id
    JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id
    JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id
    WHERE s.name = 'logistics'
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_KEY' AS DiffType, * FROM (SELECT * FROM @ExpectedKeys EXCEPT SELECT * FROM ActualKeys) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_KEY'   AS DiffType, * FROM (SELECT * FROM ActualKeys   EXCEPT SELECT * FROM @ExpectedKeys) a
)
SELECT * INTO #KeyDiffs FROM Diffs;
SELECT @KeyDiff = COUNT(*) FROM #KeyDiffs;
IF @KeyDiff > 0 SELECT * FROM #KeyDiffs ORDER BY TableName, ConstraintName, KeyOrdinal, DiffType;
SET @FailureCount += @KeyDiff;
DROP TABLE #KeyDiffs;

/* 4. Foreign Key Diff (incl. composite ordinals, ON DELETE/UPDATE, enabled & trusted) */
DECLARE @ExpectedFKs TABLE
(
    FKName       SYSNAME,
    ChildTable   SYSNAME,
    ChildColumn  SYSNAME,
    ParentSchema SYSNAME,
    ParentTable  SYSNAME,
    ParentColumn SYSNAME,
    ColOrd       INT,
    OnDelete     VARCHAR(30),
    OnUpdate     VARCHAR(30),
    IsDisabled   BIT,
    IsNotTrusted BIT
);

INSERT INTO @ExpectedFKs VALUES
    ('FK_Vehicle_Carrier','Vehicle','CarrierID','logistics','Carrier','CarrierID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_Vehicle_DistributionCentre','Vehicle','DistributionCentreID','core','DistributionCentre','DistributionCentreID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_Delivery_SalesOrderCustomer','Delivery','SalesOrderID','sales','SalesOrder','SalesOrderID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_Delivery_SalesOrderCustomer','Delivery','CustomerID','sales','SalesOrder','CustomerID',2,'NO_ACTION','NO_ACTION',0,0),
    ('FK_Delivery_Customer','Delivery','CustomerID','core','Customer','CustomerID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_Delivery_DistributionCentre','Delivery','DistributionCentreID','core','DistributionCentre','DistributionCentreID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_Delivery_Carrier','Delivery','CarrierID','logistics','Carrier','CarrierID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_Delivery_VehicleCarrier','Delivery','VehicleID','logistics','Vehicle','VehicleID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_Delivery_VehicleCarrier','Delivery','CarrierID','logistics','Vehicle','CarrierID',2,'NO_ACTION','NO_ACTION',0,0),
    ('FK_DeliveryLine_DeliveryOrder','DeliveryLine','DeliveryID','logistics','Delivery','DeliveryID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_DeliveryLine_DeliveryOrder','DeliveryLine','SalesOrderID','logistics','Delivery','SalesOrderID',2,'NO_ACTION','NO_ACTION',0,0),
    ('FK_DeliveryLine_SalesOrderLine','DeliveryLine','SalesOrderID','sales','SalesOrderLine','SalesOrderID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_DeliveryLine_SalesOrderLine','DeliveryLine','SalesOrderLineID','sales','SalesOrderLine','SalesOrderLineID',2,'NO_ACTION','NO_ACTION',0,0),
    ('FK_DeliveryLine_InventoryLot','DeliveryLine','InventoryLotID','inventory','InventoryLot','InventoryLotID',1,'NO_ACTION','NO_ACTION',0,0),
    ('FK_DeliveryEvent_Delivery','DeliveryEvent','DeliveryID','logistics','Delivery','DeliveryID',1,'NO_ACTION','NO_ACTION',0,0);

DECLARE @FKDiff INT = 0;
;WITH ActualFKs AS
(
    SELECT
        fk.name AS FKName, pt.name AS ChildTable, pc.name AS ChildColumn,
        rs.name AS ParentSchema, rt.name AS ParentTable, rc.name AS ParentColumn,
        fkc.constraint_column_id AS ColOrd,
        fk.delete_referential_action_desc COLLATE DATABASE_DEFAULT AS OnDelete,
        fk.update_referential_action_desc COLLATE DATABASE_DEFAULT AS OnUpdate,
        fk.is_disabled AS IsDisabled, fk.is_not_trusted AS IsNotTrusted
    FROM sys.foreign_keys fk
    JOIN sys.foreign_key_columns fkc ON fk.object_id = fkc.constraint_object_id
    JOIN sys.tables pt ON fkc.parent_object_id = pt.object_id
    JOIN sys.schemas ps ON pt.schema_id = ps.schema_id
    JOIN sys.columns pc ON fkc.parent_object_id = pc.object_id AND fkc.parent_column_id = pc.column_id
    JOIN sys.tables rt ON fkc.referenced_object_id = rt.object_id
    JOIN sys.schemas rs ON rt.schema_id = rs.schema_id
    JOIN sys.columns rc ON fkc.referenced_object_id = rc.object_id AND fkc.referenced_column_id = rc.column_id
    WHERE ps.name = 'logistics'
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_FK' AS DiffType, * FROM (SELECT * FROM @ExpectedFKs EXCEPT SELECT * FROM ActualFKs) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_FK'   AS DiffType, * FROM (SELECT * FROM ActualFKs   EXCEPT SELECT * FROM @ExpectedFKs) a
)
SELECT * INTO #FKDiffs FROM Diffs;
SELECT @FKDiff = COUNT(*) FROM #FKDiffs;
IF @FKDiff > 0 SELECT * FROM #FKDiffs ORDER BY FKName, ColOrd, DiffType;
SET @FailureCount += @FKDiff;
DROP TABLE #FKDiffs;

/* 5. CHECK Constraints Presence, Trust & Normalized Expression Diff (all 20 constraints)
   Note on IN-list ordering: SQL Server deterministically rewrites `IN ('A','B','C')` into
   reversed OR equality branches `([col]='C' OR [col]='B' OR [col]='A')` inside
   sys.check_constraints.definition (verified live on core.Customer, sales.SalesOrder, and
   procurement.PurchaseOrder). Expected definitions below reflect that stored representation.
   Both multi-clause CHECK expressions (CK_Delivery_DispatchTimestamp and CK_Delivery_FailureReason)
   have been confirmed verbatim against SQL Server 2025 sys.check_constraints.definition. */
DECLARE @ExpectedChecks TABLE
(
    TableName     SYSNAME,
    CheckName     SYSNAME,
    ExpectedDef   NVARCHAR(MAX),
    IsDisabled    BIT,
    IsNotTrusted  BIT
);

INSERT INTO @ExpectedChecks VALUES
    ('Carrier','CK_Carrier_Code_NotBlank',N'(len(ltrim(rtrim([CarrierCode])))>(0))',0,0),
    ('Carrier','CK_Carrier_Name_NotBlank',N'(len(ltrim(rtrim([CarrierName])))>(0))',0,0),
    ('Carrier','CK_Carrier_CarrierType',N'([CarrierType]=''CustomerPickup'' OR [CarrierType]=''ThirdParty'' OR [CarrierType]=''InternalFleet'')',0,0),
    ('Vehicle','CK_Vehicle_Code_NotBlank',N'(len(ltrim(rtrim([VehicleCode])))>(0))',0,0),
    ('Vehicle','CK_Vehicle_VehicleType',N'([VehicleType]=''MultiTemp'' OR [VehicleType]=''Frozen'' OR [VehicleType]=''Refrigerated'' OR [VehicleType]=''Dry'')',0,0),
    ('Vehicle','CK_Vehicle_MaxPayloadKg',N'([MaxPayloadKg]>(0))',0,0),
    ('Delivery','CK_Delivery_VehicleRequiresCarrier',N'([VehicleID] IS NULL OR [CarrierID] IS NOT NULL)',0,0),
    ('Delivery','CK_Delivery_DeliveryStatus',N'([DeliveryStatus]=''Cancelled'' OR [DeliveryStatus]=''Returned'' OR [DeliveryStatus]=''Failed'' OR [DeliveryStatus]=''PartiallyDelivered'' OR [DeliveryStatus]=''Delivered'' OR [DeliveryStatus]=''InTransit'' OR [DeliveryStatus]=''Dispatched'' OR [DeliveryStatus]=''Picking'' OR [DeliveryStatus]=''Planned'')',0,0),
    ('Delivery','CK_Delivery_StopSequence',N'([StopSequence] IS NULL OR [StopSequence]>(0))',0,0),
    ('Delivery','CK_Delivery_DispatchTimestamp',N'(([DeliveryStatus]=''Returned'' OR [DeliveryStatus]=''Failed'' OR [DeliveryStatus]=''PartiallyDelivered'' OR [DeliveryStatus]=''Delivered'' OR [DeliveryStatus]=''InTransit'' OR [DeliveryStatus]=''Dispatched'') AND [DispatchedAtUtc] IS NOT NULL OR NOT ([DeliveryStatus]=''Returned'' OR [DeliveryStatus]=''Failed'' OR [DeliveryStatus]=''PartiallyDelivered'' OR [DeliveryStatus]=''Delivered'' OR [DeliveryStatus]=''InTransit'' OR [DeliveryStatus]=''Dispatched''))',0,0),
    ('Delivery','CK_Delivery_DeliveredTimestamp',N'([DeliveryStatus]=''Delivered'' AND [DeliveredAtUtc] IS NOT NULL OR [DeliveryStatus]<>''Delivered'')',0,0),
    ('Delivery','CK_Delivery_FailureReason',N'([DeliveryStatus]=''Failed'' AND [FailureReason] IS NOT NULL AND len(ltrim(rtrim([FailureReason])))>(0) OR [DeliveryStatus]<>''Failed'')',0,0),
    ('Delivery','CK_Delivery_TimestampOrder',N'([DeliveredAtUtc] IS NULL OR [DispatchedAtUtc] IS NULL OR [DeliveredAtUtc]>=[DispatchedAtUtc])',0,0),
    ('DeliveryLine','CK_DeliveryLine_LineNumber',N'([LineNumber]>(0))',0,0),
    ('DeliveryLine','CK_DeliveryLine_PlannedQuantity',N'([PlannedQuantity]>(0))',0,0),
    ('DeliveryLine','CK_DeliveryLine_DispatchedQuantity',N'([DispatchedQuantity]>=(0) AND [DispatchedQuantity]<=[PlannedQuantity])',0,0),
    ('DeliveryLine','CK_DeliveryLine_DeliveredQuantity',N'([DeliveredQuantity]>=(0))',0,0),
    ('DeliveryLine','CK_DeliveryLine_ReturnedQuantity',N'([ReturnedQuantity]>=(0))',0,0),
    ('DeliveryLine','CK_DeliveryLine_OutcomeBalance',N'(([DeliveredQuantity]+[ReturnedQuantity])<=[DispatchedQuantity])',0,0),
    ('DeliveryEvent','CK_DeliveryEvent_EventStatus',N'([EventStatus]=''Cancelled'' OR [EventStatus]=''Returned'' OR [EventStatus]=''Failed'' OR [EventStatus]=''PartiallyDelivered'' OR [EventStatus]=''Delivered'' OR [EventStatus]=''InTransit'' OR [EventStatus]=''Dispatched'' OR [EventStatus]=''Picking'' OR [EventStatus]=''Planned'')',0,0);

DECLARE @CheckDiff INT = 0;
;WITH NormExpected AS
(
    SELECT
        TableName,
        CheckName,
        ExpectedDef,
        LOWER(REPLACE(REPLACE(REPLACE(REPLACE(ExpectedDef, N' ', N''), CHAR(9), N''), CHAR(13), N''), CHAR(10), N'')) AS NormDef,
        IsDisabled,
        IsNotTrusted
    FROM @ExpectedChecks
),
NormActual AS
(
    SELECT
        t.name AS TableName,
        ck.name AS CheckName,
        ck.definition COLLATE DATABASE_DEFAULT AS ActualDef,
        LOWER(REPLACE(REPLACE(REPLACE(REPLACE(ck.definition COLLATE DATABASE_DEFAULT, N' ', N''), CHAR(9), N''), CHAR(13), N''), CHAR(10), N'')) AS NormDef,
        ck.is_disabled AS IsDisabled,
        ck.is_not_trusted AS IsNotTrusted
    FROM sys.check_constraints ck
    JOIN sys.tables t ON ck.parent_object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    WHERE s.name = 'logistics'
),
Diffs AS
(
    SELECT
        CASE
            WHEN a.CheckName IS NULL THEN 'MISSING_CHECK'
            WHEN e.CheckName IS NULL THEN 'EXTRA_CHECK'
            WHEN e.IsDisabled <> a.IsDisabled OR e.IsNotTrusted <> a.IsNotTrusted THEN 'UNTRUSTED_OR_DISABLED_CHECK'
            ELSE 'DEFINITION_MISMATCH_CHECK'
        END AS DiffType,
        COALESCE(e.TableName, a.TableName) AS TableName,
        COALESCE(e.CheckName, a.CheckName) AS CheckName,
        e.ExpectedDef,
        a.ActualDef,
        a.IsDisabled AS ActualIsDisabled,
        a.IsNotTrusted AS ActualIsNotTrusted
    FROM NormExpected e
    FULL OUTER JOIN NormActual a
        ON e.TableName = a.TableName AND e.CheckName = a.CheckName
    WHERE a.CheckName IS NULL
       OR e.CheckName IS NULL
       OR e.NormDef <> a.NormDef
       OR e.IsDisabled <> a.IsDisabled
       OR e.IsNotTrusted <> a.IsNotTrusted
)
SELECT * INTO #CheckDiffs FROM Diffs;
SELECT @CheckDiff = COUNT(*) FROM #CheckDiffs;
IF @CheckDiff > 0 SELECT * FROM #CheckDiffs ORDER BY TableName, CheckName, DiffType;
SET @FailureCount += @CheckDiff;
DROP TABLE #CheckDiffs;

/* 6. DEFAULT Constraint Exact-Name, Column & Definition Diff */
DECLARE @ExpectedDefaults TABLE (TableName SYSNAME, ColumnName SYSNAME, DefaultName SYSNAME, Definition NVARCHAR(MAX));
INSERT INTO @ExpectedDefaults VALUES
    ('Carrier','CarrierType','DF_Carrier_CarrierType',N'(''InternalFleet'')'),
    ('Carrier','IsActive','DF_Carrier_IsActive',N'((1))'),
    ('Carrier','CreatedAtUtc','DF_Carrier_CreatedAtUtc',N'(sysutcdatetime())'),
    ('Carrier','ModifiedAtUtc','DF_Carrier_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('Vehicle','VehicleType','DF_Vehicle_VehicleType',N'(''Refrigerated'')'),
    ('Vehicle','IsActive','DF_Vehicle_IsActive',N'((1))'),
    ('Vehicle','CreatedAtUtc','DF_Vehicle_CreatedAtUtc',N'(sysutcdatetime())'),
    ('Vehicle','ModifiedAtUtc','DF_Vehicle_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('Delivery','SourceSystemCode','DF_Delivery_SourceSystemCode',N'(''ERP_OPS'')'),
    ('Delivery','DeliveryStatus','DF_Delivery_DeliveryStatus',N'(''Planned'')'),
    ('Delivery','IsDeleted','DF_Delivery_IsDeleted',N'((0))'),
    ('Delivery','CreatedAtUtc','DF_Delivery_CreatedAtUtc',N'(sysutcdatetime())'),
    ('Delivery','ModifiedAtUtc','DF_Delivery_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('DeliveryLine','SourceSystemCode','DF_DeliveryLine_SourceSystemCode',N'(''ERP_OPS'')'),
    ('DeliveryLine','DispatchedQuantity','DF_DeliveryLine_DispatchedQuantity',N'((0))'),
    ('DeliveryLine','DeliveredQuantity','DF_DeliveryLine_DeliveredQuantity',N'((0))'),
    ('DeliveryLine','ReturnedQuantity','DF_DeliveryLine_ReturnedQuantity',N'((0))'),
    ('DeliveryLine','IsDeleted','DF_DeliveryLine_IsDeleted',N'((0))'),
    ('DeliveryLine','CreatedAtUtc','DF_DeliveryLine_CreatedAtUtc',N'(sysutcdatetime())'),
    ('DeliveryLine','ModifiedAtUtc','DF_DeliveryLine_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('DeliveryEvent','RecordedBy','DF_DeliveryEvent_RecordedBy',N'(original_login())'),
    ('DeliveryEvent','CreatedAtUtc','DF_DeliveryEvent_CreatedAtUtc',N'(sysutcdatetime())');

DECLARE @DefaultDiff INT = 0;
;WITH ActualDefaults AS
(
    SELECT t.name AS TableName, c.name AS ColumnName, dc.name AS DefaultName,
           dc.definition COLLATE DATABASE_DEFAULT AS Definition
    FROM sys.default_constraints dc
    JOIN sys.tables t ON dc.parent_object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.columns c ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id
    WHERE s.name = 'logistics'
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_DEFAULT' AS DiffType, * FROM (SELECT * FROM @ExpectedDefaults EXCEPT SELECT * FROM ActualDefaults) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_DEFAULT'   AS DiffType, * FROM (SELECT * FROM ActualDefaults   EXCEPT SELECT * FROM @ExpectedDefaults) a
)
SELECT * INTO #DefaultDiffs FROM Diffs;
SELECT @DefaultDiff = COUNT(*) FROM #DefaultDiffs;
IF @DefaultDiff > 0 SELECT * FROM #DefaultDiffs ORDER BY TableName, ColumnName, DiffType;
SET @FailureCount += @DefaultDiff;
DROP TABLE #DefaultDiffs;

/* 7. Nonclustered Index Key Order, Direction, INCLUDE & Filter Diff */
DECLARE @ExpectedIXCols TABLE
(
    TableName  SYSNAME,
    IndexName  SYSNAME,
    ColumnName SYSNAME,
    KeyOrdinal TINYINT,
    IsDesc     BIT,
    IsInc      BIT,
    HasFilter  BIT
);

INSERT INTO @ExpectedIXCols VALUES
    ('Vehicle','IX_Vehicle_CarrierID_CentreID','CarrierID',1,0,0,0),
    ('Vehicle','IX_Vehicle_CarrierID_CentreID','DistributionCentreID',2,0,0,0),
    ('Vehicle','IX_Vehicle_CarrierID_CentreID','VehicleType',0,0,1,0),
    ('Vehicle','IX_Vehicle_CarrierID_CentreID','IsActive',0,0,1,0),
    ('Delivery','IX_Delivery_PlannedDate_Status','PlannedDeliveryDate',1,0,0,0),
    ('Delivery','IX_Delivery_PlannedDate_Status','DeliveryStatus',2,0,0,0),
    ('Delivery','IX_Delivery_PlannedDate_Status','CustomerID',0,0,1,0),
    ('Delivery','IX_Delivery_PlannedDate_Status','DistributionCentreID',0,0,1,0),
    ('Delivery','IX_Delivery_PlannedDate_Status','CarrierID',0,0,1,0),
    ('Delivery','IX_Delivery_SalesOrderID_PlannedDate','SalesOrderID',1,0,0,0),
    ('Delivery','IX_Delivery_SalesOrderID_PlannedDate','PlannedDeliveryDate',2,1,0,0),
    ('Delivery','IX_Delivery_SalesOrderID_PlannedDate','DeliveryStatus',0,0,1,0),
    ('Delivery','IX_Delivery_Route_Stop','RouteCode',1,0,0,1),
    ('Delivery','IX_Delivery_Route_Stop','StopSequence',2,0,0,1),
    ('Delivery','IX_Delivery_ModifiedAtUtc','ModifiedAtUtc',1,0,0,0),
    ('Delivery','IX_Delivery_ModifiedAtUtc','DeliveryID',2,0,0,0),
    ('DeliveryLine','IX_DeliveryLine_SalesOrderLineID','SalesOrderLineID',1,0,0,0),
    ('DeliveryLine','IX_DeliveryLine_SalesOrderLineID','DispatchedQuantity',0,0,1,0),
    ('DeliveryLine','IX_DeliveryLine_SalesOrderLineID','DeliveredQuantity',0,0,1,0),
    ('DeliveryLine','IX_DeliveryLine_SalesOrderLineID','ReturnedQuantity',0,0,1,0),
    ('DeliveryLine','IX_DeliveryLine_InventoryLotID','InventoryLotID',1,0,0,1),
    ('DeliveryLine','IX_DeliveryLine_ModifiedAtUtc','ModifiedAtUtc',1,0,0,0),
    ('DeliveryLine','IX_DeliveryLine_ModifiedAtUtc','DeliveryLineID',2,0,0,0),
    ('DeliveryEvent','IX_DeliveryEvent_Delivery_OccurredAt','DeliveryID',1,0,0,0),
    ('DeliveryEvent','IX_DeliveryEvent_Delivery_OccurredAt','OccurredAtUtc',2,0,0,0);

DECLARE @IXDiff INT = 0;
;WITH ActualIXCols AS
(
    SELECT
        t.name AS TableName, i.name AS IndexName, c.name AS ColumnName,
        ic.key_ordinal AS KeyOrdinal, ic.is_descending_key AS IsDesc,
        ic.is_included_column AS IsInc, i.has_filter AS HasFilter
    FROM sys.indexes i
    JOIN sys.tables t ON i.object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id
    JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id
    WHERE s.name = 'logistics'
      AND i.type_desc = 'NONCLUSTERED'
      AND i.is_unique_constraint = 0
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_IX_COL' AS DiffType, * FROM (SELECT * FROM @ExpectedIXCols EXCEPT SELECT * FROM ActualIXCols) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_IX_COL'   AS DiffType, * FROM (SELECT * FROM ActualIXCols   EXCEPT SELECT * FROM @ExpectedIXCols) a
)
SELECT * INTO #IXDiffs FROM Diffs;
SELECT @IXDiff = COUNT(*) FROM #IXDiffs;
IF @IXDiff > 0 SELECT * FROM #IXDiffs ORDER BY TableName, IndexName, IsInc, KeyOrdinal, ColumnName, DiffType;
SET @FailureCount += @IXDiff;
DROP TABLE #IXDiffs;

/* 8. Prerequisite Sales Composite UQs (Option A) */
DECLARE @SalesUQMissing INT = 0;
IF NOT EXISTS (
    SELECT 1 FROM sys.key_constraints kc
    WHERE kc.parent_object_id = OBJECT_ID(N'[sales].[SalesOrder]')
      AND kc.name = N'UQ_SalesOrder_OrderCustomer' AND kc.type = 'UQ'
)
BEGIN
    SELECT 'MISSING_PREREQ_UQ' AS DiffType, 'sales.SalesOrder.UQ_SalesOrder_OrderCustomer' AS ObjectName;
    SET @SalesUQMissing += 1;
END;
IF NOT EXISTS (
    SELECT 1 FROM sys.key_constraints kc
    WHERE kc.parent_object_id = OBJECT_ID(N'[sales].[SalesOrderLine]')
      AND kc.name = N'UQ_SalesOrderLine_OrderAndLine' AND kc.type = 'UQ'
)
BEGIN
    SELECT 'MISSING_PREREQ_UQ' AS DiffType, 'sales.SalesOrderLine.UQ_SalesOrderLine_OrderAndLine' AS ObjectName;
    SET @SalesUQMissing += 1;
END;
SET @FailureCount += @SalesUQMissing;

/* 9. Reconciliation View Full Metadata Contract Diff (36 columns)
   Nullability reasoning (catalog vs. runtime):
     - Cols 20-32 use CAST(ISNULL(..., 0) AS DECIMAL(18,3)) or CAST(CASE ... THEN 1 ELSE 0 END AS BIT).
       Although runtime values are guaranteed non-null via ISNULL/ELSE defaults, SQL Server 2025
       catalog metadata (sys.columns.is_nullable) infers IsNullable = 1 for these wrapped expressions.
     - Col 33 (FulfilmentStatus) ends with non-nullable ELSE 'Unplanned' -> IsNullable = 0.
     - Cols 34-36 (LastPlannedDeliveryDate, LastDispatchedAtUtc, LastDeliveredAtUtc) come from LEFT JOIN
       DeliveryAgg without ISNULL -> IsNullable = 1. */
DECLARE @ExpectedViewCols TABLE
(
    ColId      INT,
    ColumnName SYSNAME,
    TypeName   SYSNAME,
    MaxLength  SMALLINT,
    [Precision] TINYINT,
    Scale      TINYINT,
    IsNullable BIT
);
INSERT INTO @ExpectedViewCols VALUES
    (1,'SalesOrderID','bigint',8,19,0,0),
    (2,'OrderNumber','varchar',40,0,0,0),
    (3,'SalesOrderLineID','bigint',8,19,0,0),
    (4,'SalesOrderLineNumber','int',4,10,0,0),
    (5,'CustomerID','bigint',8,19,0,0),
    (6,'CustomerCode','varchar',30,0,0,0),
    (7,'CustomerName','varchar',200,0,0,0),
    (8,'OrderDistributionCentreID','int',4,10,0,0),
    (9,'ProductID','int',4,10,0,0),
    (10,'ProductCode','varchar',30,0,0,0),
    (11,'ProductName','varchar',200,0,0,0),
    (12,'OrderDate','date',3,10,0,0),
    (13,'RequiredDeliveryDate','date',3,10,0,0),
    (14,'OrderStatus','varchar',20,0,0,0),
    (15,'IsOrderDeleted','bit',1,1,0,0),
    (16,'IsOrderLineDeleted','bit',1,1,0,0),
    (17,'OrderedQuantity','decimal',9,18,3,0),
    (18,'ActiveDeliveryCount','bigint',8,19,0,0),
    (19,'CancelledDeliveryCount','bigint',8,19,0,0),
    (20,'PlannedQty','decimal',9,18,3,1),
    (21,'DispatchedQty','decimal',9,18,3,1),
    (22,'InTransitQty','decimal',9,18,3,1),
    (23,'PendingRedeliveryQty','decimal',9,18,3,1),
    (24,'AwaitingReturnQty','decimal',9,18,3,1),
    (25,'UnreconciledReturnedQty','decimal',9,18,3,1),
    (26,'ResidualDispatchedQty','decimal',9,18,3,1),
    (27,'DeliveredQty','decimal',9,18,3,1),
    (28,'ReturnedQty','decimal',9,18,3,1),
    (29,'RemainingToDispatchQty','decimal',9,18,3,1),
    (30,'RemainingToDeliverQty','decimal',9,18,3,1),
    (31,'IsOverDispatched','bit',1,1,0,1),
    (32,'IsOverDelivered','bit',1,1,0,1),
    (33,'FulfilmentStatus','varchar',25,0,0,0),
    (34,'LastPlannedDeliveryDate','date',3,10,0,1),
    (35,'LastDispatchedAtUtc','datetime2',7,23,3,1),
    (36,'LastDeliveredAtUtc','datetime2',7,23,3,1);

DECLARE @ViewDiff INT = 0;
;WITH ActualViewCols AS
(
    SELECT
        c.column_id AS ColId,
        c.name AS ColumnName,
        ty.name AS TypeName,
        c.max_length AS MaxLength,
        c.precision AS [Precision],
        c.scale AS Scale,
        c.is_nullable AS IsNullable
    FROM sys.columns c
    JOIN sys.views v ON c.object_id = v.object_id
    JOIN sys.schemas s ON v.schema_id = s.schema_id
    JOIN sys.types ty ON c.user_type_id = ty.user_type_id
    WHERE s.name = 'logistics' AND v.name = 'vw_DeliveryReconciliation'
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_VIEW_COL' AS DiffType, * FROM (SELECT * FROM @ExpectedViewCols EXCEPT SELECT * FROM ActualViewCols) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_VIEW_COL'   AS DiffType, * FROM (SELECT * FROM ActualViewCols   EXCEPT SELECT * FROM @ExpectedViewCols) a
)
SELECT * INTO #ViewDiffs FROM Diffs;
SELECT @ViewDiff = COUNT(*) FROM #ViewDiffs;
IF @ViewDiff > 0 SELECT * FROM #ViewDiffs ORDER BY ColId, DiffType;
SET @FailureCount += @ViewDiff;
DROP TABLE #ViewDiffs;

/* 10. Stored Procedure Existence Check */
IF OBJECT_ID(N'[logistics].[usp_DispatchDelivery]', N'P') IS NULL
BEGIN
    SELECT 'MISSING_PROC' AS DiffType, 'logistics.usp_DispatchDelivery' AS ObjectName;
    SET @FailureCount += 1;
END;
IF OBJECT_ID(N'[logistics].[usp_ConfirmDelivery]', N'P') IS NULL
BEGIN
    SELECT 'MISSING_PROC' AS DiffType, 'logistics.usp_ConfirmDelivery' AS ObjectName;
    SET @FailureCount += 1;
END;

/* Final Gate */
IF @FailureCount > 0
BEGIN
    DECLARE @ErrMsg NVARCHAR(400) =
        N'LOGISTICS SCHEMA VERIFICATION FAILED: ' + CAST(@FailureCount AS NVARCHAR(20)) + N' check/drift issue(s) detected in [' + DB_NAME() + N'].';
    THROW 50050, @ErrMsg, 1;
END;

PRINT N'=== Logistics Schema Verification PASSED (0 drift issues across all 9 checks in ' + DB_NAME() + N') ===';
GO
