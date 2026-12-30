/*
    Schema Verification Script : verify_core_baseline.sql
    Target Database            : DE_FOOD_SOURCE or clean dev DB (e.g., DE_FOOD_SOURCE_DEV)
    Safety                     : 100% READ-ONLY. Does NOT create, alter, or drop any object.
    Failure Behaviour          : Calls THROW 50010 when ANY check fails or ANY drift exists,
                                 returning a non-zero exit code when executed with sqlcmd -b.
    Checks Performed:
        1. Summary object counts (schemas, tables, columns, PK, UQ, FK, CHECK, DEFAULT)
        2. Column-level definition diff (type, max_length, precision, scale, nullability, identity)
        3. Primary key & unique constraint diff (name, index type, key column)
        4. Foreign key diff (name, child/parent columns, ON DELETE, ON UPDATE, enabled, trusted)
        5. CHECK constraint diff (name, definition, enabled, trusted)
        6. DEFAULT constraint diff (name, column, definition)
*/

SET NOCOUNT ON;

DECLARE @FailureCount INT = 0;

PRINT N'=== Core Baseline Verification: ' + DB_NAME() + N' ===';

/* 1. Summary Object Counts */
DECLARE @ExpectedCounts TABLE (CheckName VARCHAR(50), ExpectedCount INT, ActualCount INT);

INSERT INTO @ExpectedCounts (CheckName, ExpectedCount, ActualCount)
VALUES
    ('Schemas (custom)', 6, (
        SELECT COUNT(*) FROM sys.schemas
        WHERE name IN ('core','inventory','logistics','procurement','sales','staging')
    )),
    ('Tables (core)', 5, (
        SELECT COUNT(*) FROM sys.tables t
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'core'
          AND t.name IN ('DistributionCentre','Customer','Supplier','ProductCategory','Product')
    )),
    ('Columns (core)', 43, (
        SELECT COUNT(*) FROM sys.columns c
        JOIN sys.tables t ON c.object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'core'
          AND t.name IN ('DistributionCentre','Customer','Supplier','ProductCategory','Product')
    )),
    ('Primary Keys (core)', 5, (
        SELECT COUNT(*) FROM sys.key_constraints kc
        JOIN sys.tables t ON kc.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'core' AND kc.type = 'PK'
          AND t.name IN ('DistributionCentre','Customer','Supplier','ProductCategory','Product')
    )),
    ('Unique Constraints (core)', 5, (
        SELECT COUNT(*) FROM sys.key_constraints kc
        JOIN sys.tables t ON kc.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'core' AND kc.type = 'UQ'
          AND t.name IN ('DistributionCentre','Customer','Supplier','ProductCategory','Product')
    )),
    ('Foreign Keys (core)', 4, (
        SELECT COUNT(*) FROM sys.foreign_keys fk
        JOIN sys.tables t ON fk.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'core'
          AND t.name IN ('DistributionCentre','Customer','Supplier','ProductCategory','Product')
    )),
    ('CHECK Constraints (core)', 3, (
        SELECT COUNT(*) FROM sys.check_constraints ck
        JOIN sys.tables t ON ck.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'core'
          AND t.name IN ('DistributionCentre','Customer','Supplier','ProductCategory','Product')
    )),
    ('DEFAULT Constraints (core)', 11, (
        SELECT COUNT(*) FROM sys.default_constraints dc
        JOIN sys.tables t ON dc.parent_object_id = t.object_id
        JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name = 'core'
          AND t.name IN ('DistributionCentre','Customer','Supplier','ProductCategory','Product')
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
    IsIdentity  BIT
);

INSERT INTO @ExpectedCols VALUES
    ('DistributionCentre','DistributionCentreID','int',4,10,0,0,1),
    ('DistributionCentre','CentreCode','varchar',20,0,0,0,0),
    ('DistributionCentre','CentreName','varchar',150,0,0,0,0),
    ('DistributionCentre','City','varchar',100,0,0,0,0),
    ('DistributionCentre','Province','varchar',100,0,0,0,0),
    ('DistributionCentre','Country','varchar',100,0,0,0,0),
    ('DistributionCentre','IsActive','bit',1,1,0,0,0),
    ('DistributionCentre','CreatedAt','datetime2',6,19,0,0,0),
    ('Supplier','SupplierID','int',4,10,0,0,1),
    ('Supplier','SupplierCode','varchar',30,0,0,0,0),
    ('Supplier','SupplierName','varchar',200,0,0,0,0),
    ('Supplier','ContactEmail','varchar',255,0,0,1,0),
    ('Supplier','Phone','varchar',30,0,0,1,0),
    ('Supplier','Country','varchar',100,0,0,1,0),
    ('Supplier','IsActive','bit',1,1,0,0,0),
    ('Supplier','CreatedAt','datetime2',6,19,0,0,0),
    ('ProductCategory','ProductCategoryID','int',4,10,0,0,1),
    ('ProductCategory','CategoryCode','varchar',30,0,0,0,0),
    ('ProductCategory','CategoryName','varchar',100,0,0,0,0),
    ('ProductCategory','ParentCategoryID','int',4,10,0,1,0),
    ('ProductCategory','IsActive','bit',1,1,0,0,0),
    ('Customer','CustomerID','bigint',8,19,0,0,1),
    ('Customer','CustomerCode','varchar',30,0,0,0,0),
    ('Customer','CustomerName','varchar',200,0,0,0,0),
    ('Customer','CustomerType','varchar',30,0,0,0,0),
    ('Customer','Email','varchar',255,0,0,1,0),
    ('Customer','Phone','varchar',30,0,0,1,0),
    ('Customer','City','varchar',100,0,0,1,0),
    ('Customer','Province','varchar',100,0,0,1,0),
    ('Customer','DistributionCentreID','int',4,10,0,0,0),
    ('Customer','IsActive','bit',1,1,0,0,0),
    ('Customer','CreatedAt','datetime2',6,19,0,0,0),
    ('Product','ProductID','int',4,10,0,0,1),
    ('Product','ProductCode','varchar',30,0,0,0,0),
    ('Product','ProductName','varchar',200,0,0,0,0),
    ('Product','ProductCategoryID','int',4,10,0,0,0),
    ('Product','PrimarySupplierID','int',4,10,0,0,0),
    ('Product','UnitOfMeasure','varchar',20,0,0,0,0),
    ('Product','UnitCost','decimal',9,18,2,0,0),
    ('Product','UnitPrice','decimal',9,18,2,0,0),
    ('Product','IsPerishable','bit',1,1,0,0,0),
    ('Product','IsActive','bit',1,1,0,0,0),
    ('Product','CreatedAt','datetime2',6,19,0,0,0);

DECLARE @ColDiff INT = 0;

;WITH ActualCols AS
(
    SELECT
        t.name AS TableName,
        c.name AS ColumnName,
        ty.name AS TypeName,
        c.max_length AS MaxLength,
        c.precision AS [Precision],
        c.scale AS Scale,
        c.is_nullable AS IsNullable,
        c.is_identity AS IsIdentity
    FROM sys.columns c
    JOIN sys.tables t ON c.object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.types ty ON c.user_type_id = ty.user_type_id
    WHERE s.name = 'core'
      AND t.name IN ('DistributionCentre','Customer','Supplier','ProductCategory','Product')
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
    KeyColumn      SYSNAME
);

INSERT INTO @ExpectedKeys VALUES
    ('DistributionCentre','PK__Distribu__769BD2A5514A286A','PK','CLUSTERED','DistributionCentreID'),
    ('DistributionCentre','UQ__Distribu__9AD6D7595AE18A51','UQ','NONCLUSTERED','CentreCode'),
    ('Supplier','PK__Supplier__4BE6669453C37BB9','PK','CLUSTERED','SupplierID'),
    ('Supplier','UQ__Supplier__44BE981B160E41FB','UQ','NONCLUSTERED','SupplierCode'),
    ('ProductCategory','PK__ProductC__3224ECEE320EAAAA','PK','CLUSTERED','ProductCategoryID'),
    ('ProductCategory','UQ__ProductC__371BA95519DDF99C','UQ','NONCLUSTERED','CategoryCode'),
    ('Customer','PK__Customer__A4AE64B841C6B836','PK','CLUSTERED','CustomerID'),
    ('Customer','UQ__Customer__06678521D2898886','UQ','NONCLUSTERED','CustomerCode'),
    ('Product','PK__Product__B40CC6EDCF15E8FE','PK','CLUSTERED','ProductID'),
    ('Product','UQ__Product__2F4E024FCF25CDD4','UQ','NONCLUSTERED','ProductCode');

DECLARE @KeyDiff INT = 0;

;WITH ActualKeys AS
(
    SELECT
        t.name AS TableName,
        kc.name AS ConstraintName,
        kc.type COLLATE DATABASE_DEFAULT AS ConstraintType,
        i.type_desc COLLATE DATABASE_DEFAULT AS IndexType,
        c.name AS KeyColumn
    FROM sys.key_constraints kc
    JOIN sys.tables t ON kc.parent_object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.indexes i ON kc.parent_object_id = i.object_id AND kc.unique_index_id = i.index_id
    JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id AND ic.key_ordinal = 1
    JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id
    WHERE s.name = 'core'
      AND t.name IN ('DistributionCentre','Customer','Supplier','ProductCategory','Product')
),
Diffs AS
(
    SELECT 'MISSING_OR_MISMATCHED_KEY' AS DiffType, * FROM (SELECT * FROM @ExpectedKeys EXCEPT SELECT * FROM ActualKeys) e
    UNION ALL
    SELECT 'EXTRA_OR_MISMATCHED_KEY'   AS DiffType, * FROM (SELECT * FROM ActualKeys   EXCEPT SELECT * FROM @ExpectedKeys) a
)
SELECT * INTO #KeyDiffs FROM Diffs;

SELECT @KeyDiff = COUNT(*) FROM #KeyDiffs;
IF @KeyDiff > 0 SELECT * FROM #KeyDiffs ORDER BY TableName, ConstraintName, DiffType;
SET @FailureCount += @KeyDiff;
DROP TABLE #KeyDiffs;

/* 4. Foreign Key Diff & Trust Check */
DECLARE @ExpectedFKs TABLE
(
    FKName       SYSNAME,
    ChildTable   SYSNAME,
    ChildColumn  SYSNAME,
    ParentTable  SYSNAME,
    ParentColumn SYSNAME,
    OnDelete     VARCHAR(30),
    OnUpdate     VARCHAR(30),
    IsDisabled   BIT,
    IsNotTrusted BIT
);

INSERT INTO @ExpectedFKs VALUES
    ('FK_Customer_DistributionCentre','Customer','DistributionCentreID','DistributionCentre','DistributionCentreID','NO_ACTION','NO_ACTION',0,0),
    ('FK_Product_Category','Product','ProductCategoryID','ProductCategory','ProductCategoryID','NO_ACTION','NO_ACTION',0,0),
    ('FK_Product_Supplier','Product','PrimarySupplierID','Supplier','SupplierID','NO_ACTION','NO_ACTION',0,0),
    ('FK_ProductCategory_Parent','ProductCategory','ParentCategoryID','ProductCategory','ProductCategoryID','NO_ACTION','NO_ACTION',0,0);

DECLARE @FKDiff INT = 0;

;WITH ActualFKs AS
(
    SELECT
        fk.name AS FKName,
        pt.name AS ChildTable,
        pc.name AS ChildColumn,
        rt.name AS ParentTable,
        rc.name AS ParentColumn,
        fk.delete_referential_action_desc COLLATE DATABASE_DEFAULT AS OnDelete,
        fk.update_referential_action_desc COLLATE DATABASE_DEFAULT AS OnUpdate,
        fk.is_disabled AS IsDisabled,
        fk.is_not_trusted AS IsNotTrusted
    FROM sys.foreign_keys fk
    JOIN sys.foreign_key_columns fkc ON fk.object_id = fkc.constraint_object_id
    JOIN sys.tables pt ON fkc.parent_object_id = pt.object_id
    JOIN sys.schemas ps ON pt.schema_id = ps.schema_id
    JOIN sys.columns pc ON fkc.parent_object_id = pc.object_id AND fkc.parent_column_id = pc.column_id
    JOIN sys.tables rt ON fkc.referenced_object_id = rt.object_id
    JOIN sys.columns rc ON fkc.referenced_object_id = rc.object_id AND fkc.referenced_column_id = rc.column_id
    WHERE ps.name = 'core'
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

/* 5. CHECK Constraint Diff & Trust Check */
DECLARE @ExpectedChecks TABLE
(
    TableName    SYSNAME,
    CheckName    SYSNAME,
    Definition   NVARCHAR(MAX),
    IsDisabled   BIT,
    IsNotTrusted BIT
);

INSERT INTO @ExpectedChecks VALUES
    ('Customer','CK_Customer_Type',N'([CustomerType]=''Institution'' OR [CustomerType]=''Retail'' OR [CustomerType]=''Hotel'' OR [CustomerType]=''Restaurant'')',0,0),
    ('Product','CK_Product_Cost',N'([UnitCost]>=(0))',0,0),
    ('Product','CK_Product_Price',N'([UnitPrice]>=(0))',0,0);

DECLARE @CheckDiff INT = 0;

;WITH ActualChecks AS
(
    SELECT
        t.name AS TableName,
        ck.name AS CheckName,
        ck.definition COLLATE DATABASE_DEFAULT AS Definition,
        ck.is_disabled AS IsDisabled,
        ck.is_not_trusted AS IsNotTrusted
    FROM sys.check_constraints ck
    JOIN sys.tables t ON ck.parent_object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    WHERE s.name = 'core'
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

/* 6. DEFAULT Constraint Diff */
DECLARE @ExpectedDefaults TABLE
(
    TableName   SYSNAME,
    ColumnName  SYSNAME,
    DefaultName SYSNAME,
    Definition  NVARCHAR(MAX)
);

INSERT INTO @ExpectedDefaults VALUES
    ('DistributionCentre','Country','DF__Distribut__Count__4BAC3F29',N'(''Sri Lanka'')'),
    ('DistributionCentre','IsActive','DF__Distribut__IsAct__4CA06362',N'((1))'),
    ('DistributionCentre','CreatedAt','DF__Distribut__Creat__4D94879B',N'(sysutcdatetime())'),
    ('Supplier','IsActive','DF__Supplier__IsActi__5812160E',N'((1))'),
    ('Supplier','CreatedAt','DF__Supplier__Create__59063A47',N'(sysutcdatetime())'),
    ('ProductCategory','IsActive','DF__ProductCa__IsAct__5CD6CB2B',N'((1))'),
    ('Customer','IsActive','DF__Customer__IsActi__5165187F',N'((1))'),
    ('Customer','CreatedAt','DF__Customer__Create__52593CB8',N'(sysutcdatetime())'),
    ('Product','IsPerishable','DF__Product__IsPeris__619B8048',N'((0))'),
    ('Product','IsActive','DF__Product__IsActiv__628FA481',N'((1))'),
    ('Product','CreatedAt','DF__Product__Created__6383C8BA',N'(sysutcdatetime())');

DECLARE @DefaultDiff INT = 0;

;WITH ActualDefaults AS
(
    SELECT
        t.name AS TableName,
        c.name AS ColumnName,
        dc.name AS DefaultName,
        dc.definition COLLATE DATABASE_DEFAULT AS Definition
    FROM sys.default_constraints dc
    JOIN sys.tables t ON dc.parent_object_id = t.object_id
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    JOIN sys.columns c ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id
    WHERE s.name = 'core'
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

/* Final Gate */
IF @FailureCount > 0
BEGIN
    DECLARE @ErrMsg NVARCHAR(400) =
        N'CORE BASELINE VERIFICATION FAILED: ' + CAST(@FailureCount AS NVARCHAR(20)) + N' check/drift issue(s) detected in [' + DB_NAME() + N'].';
    THROW 50010, @ErrMsg, 1;
END;

PRINT N'=== Core Baseline Verification PASSED (0 drift issues in ' + DB_NAME() + N') ===';
GO
