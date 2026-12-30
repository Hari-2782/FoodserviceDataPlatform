/*
    Schema Verification Script : verify_sales_schema.sql
    Target Database            : DE_FOOD_SOURCE_DEV (or DE_FOOD_SOURCE after approved deploy)
    Safety                     : 100% READ-ONLY against user objects (uses local #temp tables only).
    Failure Behaviour          : Calls THROW 50020 when ANY check fails or ANY drift exists,
                                 returning a non-zero exit code when executed with sqlcmd -b.
    Strict Checks Performed:
        1. Summary object counts (tables, views, columns, PK, UQ, FK, CHECK, DEFAULT, nonclustered IX)
        2. Column-level definition diff (type, max_length, precision, scale, nullability, identity, computed)
        3. Primary key & unique constraint diff (name, type, index type, key ordinal, column, direction)
        4. Foreign key diff & trust check (name, child/parent schema/table/column, ON DELETE/UPDATE, trust)
        5. CHECK constraint exact-definition diff & trust check (all 13 definitions)
        6. DEFAULT constraint exact-definition diff (all 16 definitions)
        7. Nonclustered index key, direction & included-column diff (all 6 indexes)
        8. Persisted computed column diff (is_persisted + exact expression)
        9. View output-column contract diff (sales.vw_SalesOrderReconciliation, 16 columns)
*/

SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;

DECLARE @FailureCount INT = 0;

PRINT N'=== Sales Schema Verification: ' + DB_NAME() + N' ===';

/* 1. Summary Object Counts */
DECLARE @ExpectedCounts TABLE (CheckName VARCHAR(55), ExpectedCount INT, ActualCount INT);

INSERT INTO @ExpectedCounts (CheckName, ExpectedCount, ActualCount)
VALUES
    ('Tables (sales)', 2, (
        SELECT COUNT(*) FROM sys.tables t
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'sales' AND t.name IN ('SalesOrder','SalesOrderLine')
    )),
    ('Views (sales)', 1, (
        SELECT COUNT(*) FROM sys.views v
        JOIN sys.schemas s ON v.schema_id = s.schema_id
        WHERE s.name = 'sales' AND v.name = 'vw_SalesOrderReconciliation'
    )),
    ('Columns (sales)', 34, (
        SELECT COUNT(*) FROM sys.columns c
        JOIN sys.tables t ON c.object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'sales' AND t.name IN ('SalesOrder','SalesOrderLine')
    )),
    ('Primary Keys (sales)', 2, (
        SELECT COUNT(*) FROM sys.key_constraints kc
        JOIN sys.tables t ON kc.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'sales' AND kc.type = 'PK'
          AND t.name IN ('SalesOrder','SalesOrderLine')
    )),
    ('Unique Constraints (sales)', 6, (
        SELECT COUNT(*) FROM sys.key_constraints kc
        JOIN sys.tables t ON kc.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'sales' AND kc.type = 'UQ'
          AND t.name IN ('SalesOrder','SalesOrderLine')
    )),
    ('Foreign Keys (sales)', 4, (
        SELECT COUNT(*) FROM sys.foreign_keys fk
        JOIN sys.tables t ON fk.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'sales' AND t.name IN ('SalesOrder','SalesOrderLine')
    )),
    ('CHECK Constraints (sales)', 13, (
        SELECT COUNT(*) FROM sys.check_constraints ck
        JOIN sys.tables t ON ck.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'sales' AND t.name IN ('SalesOrder','SalesOrderLine')
    )),
    ('DEFAULT Constraints (sales)', 16, (
        SELECT COUNT(*) FROM sys.default_constraints dc
        JOIN sys.tables t ON dc.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'sales' AND t.name IN ('SalesOrder','SalesOrderLine')
    )),
    ('Nonclustered Indexes (sales, non-UQ)', 6, (
        SELECT COUNT(*) FROM sys.indexes i
        JOIN sys.tables t ON i.object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'sales'
          AND t.name IN ('SalesOrder','SalesOrderLine')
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

/* 2. Column-Level Baseline Diff */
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
    ('SalesOrder','SalesOrderID','bigint',8,19,0,0,1,0),
    ('SalesOrder','SourceSystemCode','varchar',30,0,0,0,0,0),
    ('SalesOrder','SourceOrderID','varchar',50,0,0,0,0,0),
    ('SalesOrder','OrderNumber','varchar',40,0,0,0,0,0),
    ('SalesOrder','CustomerID','bigint',8,19,0,0,0,0),
    ('SalesOrder','DistributionCentreID','int',4,10,0,0,0,0),
    ('SalesOrder','OrderDate','date',3,10,0,0,0,0),
    ('SalesOrder','RequiredDeliveryDate','date',3,10,0,0,0,0),
    ('SalesOrder','OrderStatus','varchar',20,0,0,0,0,0),
    ('SalesOrder','CurrencyCode','char',3,0,0,0,0,0),
    ('SalesOrder','SubTotalAmount','decimal',9,19,4,0,0,0),
    ('SalesOrder','DiscountTotalAmount','decimal',9,19,4,0,0,0),
    ('SalesOrder','TaxTotalAmount','decimal',9,19,4,0,0,0),
    ('SalesOrder','OrderTotalAmount','decimal',9,19,4,0,0,0),
    ('SalesOrder','IsDeleted','bit',1,1,0,0,0,0),
    ('SalesOrder','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('SalesOrder','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('SalesOrder','RowVer','timestamp',8,0,0,0,0,0),
    ('SalesOrderLine','SalesOrderLineID','bigint',8,19,0,0,1,0),
    ('SalesOrderLine','SalesOrderID','bigint',8,19,0,0,0,0),
    ('SalesOrderLine','LineNumber','int',4,10,0,0,0,0),
    ('SalesOrderLine','SourceSystemCode','varchar',30,0,0,0,0,0),
    ('SalesOrderLine','SourceOrderLineID','varchar',60,0,0,0,0,0),
    ('SalesOrderLine','ProductID','int',4,10,0,0,0,0),
    ('SalesOrderLine','OrderedQuantity','decimal',9,18,3,0,0,0),
    ('SalesOrderLine','UnitPrice','decimal',9,19,4,0,0,0),
    ('SalesOrderLine','DiscountRate','decimal',5,5,4,0,0,0),
    ('SalesOrderLine','DiscountAmount','decimal',9,19,4,0,0,0),
    ('SalesOrderLine','GrossLineAmount','decimal',9,19,4,1,0,1),
    ('SalesOrderLine','NetLineTotal','decimal',9,19,4,1,0,1),
    ('SalesOrderLine','IsDeleted','bit',1,1,0,0,0,0),
    ('SalesOrderLine','CreatedAtUtc','datetime2',7,23,3,0,0,0),
    ('SalesOrderLine','ModifiedAtUtc','datetime2',7,23,3,0,0,0),
    ('SalesOrderLine','RowVer','timestamp',8,0,0,0,0,0);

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
    WHERE s.name = 'sales' AND t.name IN ('SalesOrder','SalesOrderLine')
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

/* 3. Primary Key & Unique Constraint Diff */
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
    ('SalesOrder','PK_SalesOrder','PK','CLUSTERED',1,'SalesOrderID',0),
    ('SalesOrder','UQ_SalesOrder_OrderCustomer','UQ','NONCLUSTERED',1,'SalesOrderID',0),
    ('SalesOrder','UQ_SalesOrder_OrderCustomer','UQ','NONCLUSTERED',2,'CustomerID',0),
    ('SalesOrder','UQ_SalesOrder_OrderNumber','UQ','NONCLUSTERED',1,'OrderNumber',0),
    ('SalesOrder','UQ_SalesOrder_SourceKey','UQ','NONCLUSTERED',1,'SourceSystemCode',0),
    ('SalesOrder','UQ_SalesOrder_SourceKey','UQ','NONCLUSTERED',2,'SourceOrderID',0),
    ('SalesOrderLine','PK_SalesOrderLine','PK','CLUSTERED',1,'SalesOrderLineID',0),
    ('SalesOrderLine','UQ_SalesOrderLine_OrderAndLine','UQ','NONCLUSTERED',1,'SalesOrderID',0),
    ('SalesOrderLine','UQ_SalesOrderLine_OrderAndLine','UQ','NONCLUSTERED',2,'SalesOrderLineID',0),
    ('SalesOrderLine','UQ_SalesOrderLine_OrderLineNumber','UQ','NONCLUSTERED',1,'SalesOrderID',0),
    ('SalesOrderLine','UQ_SalesOrderLine_OrderLineNumber','UQ','NONCLUSTERED',2,'LineNumber',0),
    ('SalesOrderLine','UQ_SalesOrderLine_SourceKey','UQ','NONCLUSTERED',1,'SourceSystemCode',0),
    ('SalesOrderLine','UQ_SalesOrderLine_SourceKey','UQ','NONCLUSTERED',2,'SourceOrderLineID',0);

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
    WHERE s.name = 'sales'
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

/* 4. Foreign Key Diff & Trust Check */
DECLARE @ExpectedFKs TABLE
(
    FKName       SYSNAME,
    ChildTable   SYSNAME,
    ChildColumn  SYSNAME,
    ParentSchema SYSNAME,
    ParentTable  SYSNAME,
    ParentColumn SYSNAME,
    OnDelete     VARCHAR(30),
    OnUpdate     VARCHAR(30),
    IsDisabled   BIT,
    IsNotTrusted BIT
);

INSERT INTO @ExpectedFKs VALUES
    ('FK_SalesOrder_Customer','SalesOrder','CustomerID','core','Customer','CustomerID','NO_ACTION','NO_ACTION',0,0),
    ('FK_SalesOrder_DistributionCentre','SalesOrder','DistributionCentreID','core','DistributionCentre','DistributionCentreID','NO_ACTION','NO_ACTION',0,0),
    ('FK_SalesOrderLine_SalesOrder','SalesOrderLine','SalesOrderID','sales','SalesOrder','SalesOrderID','NO_ACTION','NO_ACTION',0,0),
    ('FK_SalesOrderLine_Product','SalesOrderLine','ProductID','core','Product','ProductID','NO_ACTION','NO_ACTION',0,0);

DECLARE @FKDiff INT = 0;

;WITH ActualFKs AS
(
    SELECT
        fk.name AS FKName, pt.name AS ChildTable, pc.name AS ChildColumn,
        rs.name AS ParentSchema, rt.name AS ParentTable, rc.name AS ParentColumn,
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
    WHERE ps.name = 'sales'
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_FK' AS DiffType, * FROM (SELECT * FROM @ExpectedFKs EXCEPT SELECT * FROM ActualFKs) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_FK'   AS DiffType, * FROM (SELECT * FROM ActualFKs   EXCEPT SELECT * FROM @ExpectedFKs) a
)
SELECT * INTO #FKDiffs FROM Diffs;
SELECT @FKDiff = COUNT(*) FROM #FKDiffs;
IF @FKDiff > 0 SELECT * FROM #FKDiffs ORDER BY FKName, DiffType;
SET @FailureCount += @FKDiff;
DROP TABLE #FKDiffs;

/* 5. CHECK Constraint Exact-Definition Diff & Trust Check */
DECLARE @ExpectedChecks TABLE
(
    TableName    SYSNAME,
    CheckName    SYSNAME,
    Definition   NVARCHAR(MAX),
    IsDisabled   BIT,
    IsNotTrusted BIT
);

INSERT INTO @ExpectedChecks VALUES
    ('SalesOrder','CK_SalesOrder_CurrencyCode',N'(len([CurrencyCode])=(3))',0,0),
    ('SalesOrder','CK_SalesOrder_DiscountTotalAmount',N'([DiscountTotalAmount]>=(0) AND [DiscountTotalAmount]<=[SubTotalAmount])',0,0),
    ('SalesOrder','CK_SalesOrder_HeaderTotalMath',N'([OrderTotalAmount]=(([SubTotalAmount]-[DiscountTotalAmount])+[TaxTotalAmount]))',0,0),
    ('SalesOrder','CK_SalesOrder_OrderStatus',N'([OrderStatus]=''Returned'' OR [OrderStatus]=''Cancelled'' OR [OrderStatus]=''Delivered'' OR [OrderStatus]=''Dispatched'' OR [OrderStatus]=''Picking'' OR [OrderStatus]=''Confirmed'' OR [OrderStatus]=''Pending'')',0,0),
    ('SalesOrder','CK_SalesOrder_OrderTotalAmount',N'([OrderTotalAmount]>=(0))',0,0),
    ('SalesOrder','CK_SalesOrder_RequiredDeliveryDate',N'([RequiredDeliveryDate]>=[OrderDate])',0,0),
    ('SalesOrder','CK_SalesOrder_SubTotalAmount',N'([SubTotalAmount]>=(0))',0,0),
    ('SalesOrder','CK_SalesOrder_TaxTotalAmount',N'([TaxTotalAmount]>=(0))',0,0),
    ('SalesOrderLine','CK_SalesOrderLine_DiscountAmount',N'([DiscountAmount]>=(0) AND [DiscountAmount]<=round([OrderedQuantity]*[UnitPrice],(4)))',0,0),
    ('SalesOrderLine','CK_SalesOrderLine_DiscountRate',N'([DiscountRate]>=(0) AND [DiscountRate]<=(1))',0,0),
    ('SalesOrderLine','CK_SalesOrderLine_LineNumber',N'([LineNumber]>(0))',0,0),
    ('SalesOrderLine','CK_SalesOrderLine_OrderedQuantity',N'([OrderedQuantity]>(0))',0,0),
    ('SalesOrderLine','CK_SalesOrderLine_UnitPrice',N'([UnitPrice]>=(0))',0,0);

DECLARE @CheckDiff INT = 0;

;WITH ActualChecks AS
(
    SELECT
        t.name AS TableName, ck.name AS CheckName,
        ck.definition COLLATE DATABASE_DEFAULT AS Definition,
        ck.is_disabled AS IsDisabled, ck.is_not_trusted AS IsNotTrusted
    FROM sys.check_constraints ck
    JOIN sys.tables t ON ck.parent_object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    WHERE s.name = 'sales'
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_CHECK' AS DiffType, * FROM (SELECT * FROM @ExpectedChecks EXCEPT SELECT * FROM ActualChecks) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_CHECK'   AS DiffType, * FROM (SELECT * FROM ActualChecks   EXCEPT SELECT * FROM @ExpectedChecks) a
)
SELECT * INTO #CheckDiffs FROM Diffs;
SELECT @CheckDiff = COUNT(*) FROM #CheckDiffs;
IF @CheckDiff > 0 SELECT * FROM #CheckDiffs ORDER BY TableName, CheckName, DiffType;
SET @FailureCount += @CheckDiff;
DROP TABLE #CheckDiffs;

/* 6. DEFAULT Constraint Exact-Definition Diff */
DECLARE @ExpectedDefaults TABLE
(
    TableName   SYSNAME,
    ColumnName  SYSNAME,
    DefaultName SYSNAME,
    Definition  NVARCHAR(MAX)
);

INSERT INTO @ExpectedDefaults VALUES
    ('SalesOrder','CreatedAtUtc','DF_SalesOrder_CreatedAtUtc',N'(sysutcdatetime())'),
    ('SalesOrder','CurrencyCode','DF_SalesOrder_CurrencyCode',N'(''LKR'')'),
    ('SalesOrder','DiscountTotalAmount','DF_SalesOrder_DiscountTotalAmount',N'((0))'),
    ('SalesOrder','IsDeleted','DF_SalesOrder_IsDeleted',N'((0))'),
    ('SalesOrder','ModifiedAtUtc','DF_SalesOrder_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('SalesOrder','OrderStatus','DF_SalesOrder_OrderStatus',N'(''Pending'')'),
    ('SalesOrder','OrderTotalAmount','DF_SalesOrder_OrderTotalAmount',N'((0))'),
    ('SalesOrder','SourceSystemCode','DF_SalesOrder_SourceSystemCode',N'(''ERP_OPS'')'),
    ('SalesOrder','SubTotalAmount','DF_SalesOrder_SubTotalAmount',N'((0))'),
    ('SalesOrder','TaxTotalAmount','DF_SalesOrder_TaxTotalAmount',N'((0))'),
    ('SalesOrderLine','CreatedAtUtc','DF_SalesOrderLine_CreatedAtUtc',N'(sysutcdatetime())'),
    ('SalesOrderLine','DiscountAmount','DF_SalesOrderLine_DiscountAmount',N'((0))'),
    ('SalesOrderLine','DiscountRate','DF_SalesOrderLine_DiscountRate',N'((0))'),
    ('SalesOrderLine','IsDeleted','DF_SalesOrderLine_IsDeleted',N'((0))'),
    ('SalesOrderLine','ModifiedAtUtc','DF_SalesOrderLine_ModifiedAtUtc',N'(sysutcdatetime())'),
    ('SalesOrderLine','SourceSystemCode','DF_SalesOrderLine_SourceSystemCode',N'(''ERP_OPS'')');

DECLARE @DefaultDiff INT = 0;

;WITH ActualDefaults AS
(
    SELECT
        t.name AS TableName, c.name AS ColumnName, dc.name AS DefaultName,
        dc.definition COLLATE DATABASE_DEFAULT AS Definition
    FROM sys.default_constraints dc
    JOIN sys.tables t ON dc.parent_object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.columns c ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id
    WHERE s.name = 'sales'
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

/* 7. Nonclustered Index Key, Direction & Included-Column Diff */
DECLARE @ExpectedIXCols TABLE
(
    TableName  SYSNAME,
    IndexName  SYSNAME,
    ColumnName SYSNAME,
    KeyOrdinal TINYINT,
    IsDesc     BIT,
    IsInc      BIT
);

INSERT INTO @ExpectedIXCols VALUES
    ('SalesOrder','IX_SalesOrder_CustomerID_OrderDate','CustomerID',1,0,0),
    ('SalesOrder','IX_SalesOrder_CustomerID_OrderDate','OrderDate',2,1,0),
    ('SalesOrder','IX_SalesOrder_CustomerID_OrderDate','OrderStatus',0,0,1),
    ('SalesOrder','IX_SalesOrder_CustomerID_OrderDate','OrderTotalAmount',0,0,1),
    ('SalesOrder','IX_SalesOrder_DistributionCentreID_OrderDate','DistributionCentreID',1,0,0),
    ('SalesOrder','IX_SalesOrder_DistributionCentreID_OrderDate','OrderDate',2,1,0),
    ('SalesOrder','IX_SalesOrder_ModifiedAtUtc','ModifiedAtUtc',1,0,0),
    ('SalesOrder','IX_SalesOrder_ModifiedAtUtc','SalesOrderID',2,0,0),
    ('SalesOrder','IX_SalesOrder_OrderDate_Status','OrderDate',1,0,0),
    ('SalesOrder','IX_SalesOrder_OrderDate_Status','OrderStatus',2,0,0),
    ('SalesOrder','IX_SalesOrder_OrderDate_Status','CustomerID',0,0,1),
    ('SalesOrder','IX_SalesOrder_OrderDate_Status','DistributionCentreID',0,0,1),
    ('SalesOrder','IX_SalesOrder_OrderDate_Status','OrderTotalAmount',0,0,1),
    ('SalesOrderLine','IX_SalesOrderLine_ModifiedAtUtc','ModifiedAtUtc',1,0,0),
    ('SalesOrderLine','IX_SalesOrderLine_ModifiedAtUtc','SalesOrderLineID',2,0,0),
    ('SalesOrderLine','IX_SalesOrderLine_ProductID','ProductID',1,0,0),
    ('SalesOrderLine','IX_SalesOrderLine_ProductID','NetLineTotal',0,0,1),
    ('SalesOrderLine','IX_SalesOrderLine_ProductID','OrderedQuantity',0,0,1),
    ('SalesOrderLine','IX_SalesOrderLine_ProductID','SalesOrderID',0,0,1);

DECLARE @IXDiff INT = 0;

;WITH ActualIXCols AS
(
    SELECT
        t.name AS TableName, i.name AS IndexName, c.name AS ColumnName,
        ic.key_ordinal AS KeyOrdinal, ic.is_descending_key AS IsDesc, ic.is_included_column AS IsInc
    FROM sys.indexes i
    JOIN sys.tables t ON i.object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id
    JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id
    WHERE s.name = 'sales'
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

/* 8. Persisted Computed Column Diff */
DECLARE @ExpectedComp TABLE
(
    TableName   SYSNAME,
    ColumnName  SYSNAME,
    IsPersisted BIT,
    Definition  NVARCHAR(MAX)
);

INSERT INTO @ExpectedComp VALUES
    ('SalesOrderLine','GrossLineAmount',1,N'(CONVERT([decimal](19,4),round([OrderedQuantity]*[UnitPrice],(4))))'),
    ('SalesOrderLine','NetLineTotal',1,N'(CONVERT([decimal](19,4),round([OrderedQuantity]*[UnitPrice]-[DiscountAmount],(4))))');

DECLARE @CompDiff INT = 0;

;WITH ActualComp AS
(
    SELECT
        t.name AS TableName, c.name AS ColumnName, cc.is_persisted AS IsPersisted,
        cc.definition COLLATE DATABASE_DEFAULT AS Definition
    FROM sys.computed_columns cc
    JOIN sys.tables t ON cc.object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.columns c ON cc.object_id = c.object_id AND cc.column_id = c.column_id
    WHERE s.name = 'sales'
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_COMPUTED' AS DiffType, * FROM (SELECT * FROM @ExpectedComp EXCEPT SELECT * FROM ActualComp) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_COMPUTED'   AS DiffType, * FROM (SELECT * FROM ActualComp   EXCEPT SELECT * FROM @ExpectedComp) a
)
SELECT * INTO #CompDiffs FROM Diffs;
SELECT @CompDiff = COUNT(*) FROM #CompDiffs;
IF @CompDiff > 0 SELECT * FROM #CompDiffs ORDER BY TableName, ColumnName, DiffType;
SET @FailureCount += @CompDiff;
DROP TABLE #CompDiffs;

/* 9. Reconciliation View Output-Column Contract Diff */
DECLARE @ExpectedViewCols TABLE (ColId INT, ColumnName SYSNAME, TypeName SYSNAME);
INSERT INTO @ExpectedViewCols VALUES
    (1,'SalesOrderID','bigint'),
    (2,'OrderNumber','varchar'),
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
    (16,'IsReconciled','bit');

DECLARE @ViewDiff INT = 0;

;WITH ActualViewCols AS
(
    SELECT c.column_id AS ColId, c.name AS ColumnName, ty.name AS TypeName
    FROM sys.columns c
    JOIN sys.views v ON c.object_id = v.object_id
    JOIN sys.schemas s ON v.schema_id = s.schema_id
    JOIN sys.types ty ON c.user_type_id = ty.user_type_id
    WHERE s.name = 'sales' AND v.name = 'vw_SalesOrderReconciliation'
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

/* Final Gate */
IF @FailureCount > 0
BEGIN
    DECLARE @ErrMsg NVARCHAR(400) =
        N'SALES SCHEMA VERIFICATION FAILED: ' + CAST(@FailureCount AS NVARCHAR(20)) + N' check/drift issue(s) detected in [' + DB_NAME() + N'].';
    THROW 50020, @ErrMsg, 1;
END;

PRINT N'=== Sales Schema Verification PASSED (0 drift issues across all 9 checks in ' + DB_NAME() + N') ===';
GO
