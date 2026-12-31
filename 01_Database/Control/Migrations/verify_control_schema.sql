/*
    Verification Script : verify_control_schema.sql
    Target Database     : DE_FOOD_CONTROL ONLY
    Purpose             : Strictly read-only schema & metadata drift verifier for the [ctl]
                          foundation. Validates:
                            1. Schema, table, view, and procedure counts (+ unexpected objects).
                            2. ALL 75 columns (ordinal, name, base type, max_length, precision,
                               scale, nullability).
                            3. ALL 5 PKs and 5 UQs (names + ordered key columns & direction).
                            4. ALL 6 FKs (names, referenced table, ordered column pairs, enabled
                               & trusted).
                            5. ALL 31 CHECK constraints (names, enabled & trusted, normalized
                               expression tokens — documented note below for SQL Server catalog
                               parenthesis normalization).
                            6. ALL 24 DEFAULT constraints (names, column, normalized token).
                            7. ALL 11 nonclustered non-UQ indexes (uniqueness, key order/dir,
                               INCLUDE columns, filter definition).
                            8. [ctl].[usp_AdvanceWatermark] presence & key enforcement markers.
                          Throws 50050 on any drift. Never modifies any object or data.

    Note on CHECK/DEFAULT catalog normalization:
        SQL Server stores expressions with canonical outer/inner parentheses and spacing
        (e.g. LEN/LTRIM/RTRIM and OR/AND grouping). Comparisons strip whitespace and
        outermost parentheses after uppercasing; final catalog wording should be confirmed
        against live SQL Server 2025 sys.check_constraints / sys.default_constraints on the
        first approved deployment (just as done in Logistics Phase 2).
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;

DECLARE @ActualDb SYSNAME = DB_NAME();
IF @ActualDb NOT IN (N'DE_FOOD_CONTROL', N'DE_FOOD_CONTROL_TEST')
BEGIN
    DECLARE @DbMsg NVARCHAR(400) =
        N'SAFETY ABORT: verify_control_schema.sql targets DE_FOOD_CONTROL or DE_FOOD_CONTROL_TEST only (connected: [' + @ActualDb + N']).';
    THROW 50003, @DbMsg, 1;
END;

PRINT N'=== Control Database Verification: ' + @ActualDb + N' ===';

DECLARE @Issues INT = 0;

/* --- 1. Summary object count checks --- */
DECLARE @Checks TABLE
(
    [CheckName]     NVARCHAR(80) NOT NULL,
    [ExpectedCount] INT          NOT NULL,
    [ActualCount]   INT          NOT NULL
);

INSERT INTO @Checks VALUES
    (N'Schema (ctl)', 1, CASE WHEN SCHEMA_ID(N'ctl') IS NOT NULL THEN 1 ELSE 0 END),
    (N'Tables (ctl)', 5, (SELECT COUNT(*) FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = N'ctl' AND t.name IN (N'Pipeline', N'BatchRun', N'Watermark', N'DataQualityResult', N'RejectQuarantine'))),
    (N'Unexpected Tables (ctl)', 0, (SELECT COUNT(*) FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id WHERE s.name = N'ctl' AND t.name NOT IN (N'Pipeline', N'BatchRun', N'Watermark', N'DataQualityResult', N'RejectQuarantine'))),
    (N'Unexpected Views (ctl)', 0, (SELECT COUNT(*) FROM sys.views v JOIN sys.schemas s ON v.schema_id = s.schema_id WHERE s.name = N'ctl')),
    (N'Stored Procedures (ctl)', 1, (SELECT COUNT(*) FROM sys.procedures p JOIN sys.schemas s ON p.schema_id = s.schema_id WHERE s.name = N'ctl' AND p.name = N'usp_AdvanceWatermark')),
    (N'Unexpected Procedures (ctl)', 0, (SELECT COUNT(*) FROM sys.procedures p JOIN sys.schemas s ON p.schema_id = s.schema_id WHERE s.name = N'ctl' AND p.name <> N'usp_AdvanceWatermark')),
    (N'Columns (ctl)', 75, (SELECT COUNT(*) FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl')),
    (N'Primary Keys (ctl)', 5, (SELECT COUNT(*) FROM sys.key_constraints kc JOIN sys.tables t ON t.object_id = kc.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl' AND kc.type = 'PK')),
    (N'Unique Constraints (ctl)', 5, (SELECT COUNT(*) FROM sys.key_constraints kc JOIN sys.tables t ON t.object_id = kc.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl' AND kc.type = 'UQ')),
    (N'Foreign Keys Enabled & Trusted (ctl)', 6, (SELECT COUNT(*) FROM sys.foreign_keys fk JOIN sys.tables t ON t.object_id = fk.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl' AND fk.is_disabled = 0 AND fk.is_not_trusted = 0)),
    (N'Disabled/Untrusted FKs (ctl)', 0, (SELECT COUNT(*) FROM sys.foreign_keys fk JOIN sys.tables t ON t.object_id = fk.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl' AND (fk.is_disabled = 1 OR fk.is_not_trusted = 1))),
    (N'CHECK Constraints Enabled & Trusted (ctl)', 31, (SELECT COUNT(*) FROM sys.check_constraints ck JOIN sys.tables t ON t.object_id = ck.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl' AND ck.is_disabled = 0 AND ck.is_not_trusted = 0)),
    (N'Disabled/Untrusted CHECKs (ctl)', 0, (SELECT COUNT(*) FROM sys.check_constraints ck JOIN sys.tables t ON t.object_id = ck.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl' AND (ck.is_disabled = 1 OR ck.is_not_trusted = 1))),
    (N'DEFAULT Constraints (ctl)', 24, (SELECT COUNT(*) FROM sys.default_constraints dc JOIN sys.tables t ON t.object_id = dc.parent_object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl')),
    (N'Nonclustered Indexes (ctl, non-UQ)', 11, (SELECT COUNT(*) FROM sys.indexes i JOIN sys.tables t ON t.object_id = i.object_id JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl' AND i.type = 2 AND i.is_primary_key = 0 AND i.is_unique_constraint = 0));

SELECT [CheckName], [ExpectedCount], [ActualCount],
       CASE WHEN [ExpectedCount] = [ActualCount] THEN N'PASS' ELSE N'FAIL' END AS [Status]
FROM @Checks;
SELECT @Issues += COUNT(*) FROM @Checks WHERE [ExpectedCount] <> [ActualCount];

/* --- 2. Full column metadata validation (all 75 columns) --- */
DECLARE @ExpectedCols TABLE ([TableName] SYSNAME, [ColOrd] INT, [ColName] SYSNAME, [BaseType] SYSNAME, [MaxLen] INT, [Prec] INT, [Scale] INT, [IsNullable] BIT);
INSERT INTO @ExpectedCols VALUES
    (N'Pipeline', 1, N'PipelineID', N'int', 4, 10, 0, 0),
    (N'Pipeline', 2, N'PipelineCode', N'varchar', 40, 0, 0, 0),
    (N'Pipeline', 3, N'PipelineName', N'varchar', 150, 0, 0, 0),
    (N'Pipeline', 4, N'TargetLayer', N'varchar', 20, 0, 0, 0),
    (N'Pipeline', 5, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'Pipeline', 6, N'TargetDatabase', N'sysname', 256, 0, 0, 0),
    (N'Pipeline', 7, N'IsEnabled', N'bit', 1, 1, 0, 0),
    (N'Pipeline', 8, N'Description', N'nvarchar', 1000, 0, 0, 1),
    (N'Pipeline', 9, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'Pipeline', 10, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'BatchRun', 1, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'BatchRun', 2, N'PipelineID', N'int', 4, 10, 0, 0),
    (N'BatchRun', 3, N'RunGuid', N'uniqueidentifier', 16, 0, 0, 0),
    (N'BatchRun', 4, N'RetryOfBatchID', N'bigint', 8, 19, 0, 1),
    (N'BatchRun', 5, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'BatchRun', 6, N'TargetDatabase', N'sysname', 256, 0, 0, 0),
    (N'BatchRun', 7, N'Status', N'varchar', 20, 0, 0, 0),
    (N'BatchRun', 8, N'TriggerSource', N'varchar', 30, 0, 0, 0),
    (N'BatchRun', 9, N'StartedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'BatchRun', 10, N'EndedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'BatchRun', 11, N'RowsExtracted', N'bigint', 8, 19, 0, 0),
    (N'BatchRun', 12, N'RowsStaged', N'bigint', 8, 19, 0, 0),
    (N'BatchRun', 13, N'RowsInserted', N'bigint', 8, 19, 0, 0),
    (N'BatchRun', 14, N'RowsUpdated', N'bigint', 8, 19, 0, 0),
    (N'BatchRun', 15, N'RowsRejected', N'bigint', 8, 19, 0, 0),
    (N'BatchRun', 16, N'StagingRetainedUntilUtc', N'datetime2', 7, 23, 3, 1),
    (N'BatchRun', 17, N'ErrorCode', N'int', 4, 10, 0, 1),
    (N'BatchRun', 18, N'ErrorMessage', N'nvarchar', 4000, 0, 0, 1),
    (N'BatchRun', 19, N'HostName', N'nvarchar', 256, 0, 0, 0),
    (N'BatchRun', 20, N'ExecutedBy', N'nvarchar', 256, 0, 0, 0),
    (N'BatchRun', 21, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'BatchRun', 22, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'Watermark', 1, N'WatermarkID', N'int', 4, 10, 0, 0),
    (N'Watermark', 2, N'PipelineID', N'int', 4, 10, 0, 0),
    (N'Watermark', 3, N'SourceDatabase', N'sysname', 256, 0, 0, 0),
    (N'Watermark', 4, N'SourceSchema', N'sysname', 256, 0, 0, 0),
    (N'Watermark', 5, N'SourceTable', N'sysname', 256, 0, 0, 0),
    (N'Watermark', 6, N'ExtractionStrategy', N'varchar', 20, 0, 0, 0),
    (N'Watermark', 7, N'PrimaryWatermarkCol', N'sysname', 256, 0, 0, 1),
    (N'Watermark', 8, N'SecondaryKeyCol', N'sysname', 256, 0, 0, 1),
    (N'Watermark', 9, N'LastWatermarkUtc', N'datetime2', 7, 23, 3, 1),
    (N'Watermark', 10, N'LastSecondaryKey', N'bigint', 8, 19, 0, 1),
    (N'Watermark', 11, N'LookbackSeconds', N'int', 4, 10, 0, 0),
    (N'Watermark', 12, N'LastReconciledBatchID', N'bigint', 8, 19, 0, 1),
    (N'Watermark', 13, N'IsActive', N'bit', 1, 1, 0, 0),
    (N'Watermark', 14, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'Watermark', 15, N'ModifiedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'DataQualityResult', 1, N'ResultID', N'bigint', 8, 19, 0, 0),
    (N'DataQualityResult', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'DataQualityResult', 3, N'RuleCode', N'varchar', 40, 0, 0, 0),
    (N'DataQualityResult', 4, N'RuleName', N'varchar', 150, 0, 0, 0),
    (N'DataQualityResult', 5, N'TargetObject', N'varchar', 128, 0, 0, 0),
    (N'DataQualityResult', 6, N'Severity', N'varchar', 15, 0, 0, 0),
    (N'DataQualityResult', 7, N'ExpectedValue', N'nvarchar', 400, 0, 0, 1),
    (N'DataQualityResult', 8, N'ActualValue', N'nvarchar', 400, 0, 0, 1),
    (N'DataQualityResult', 9, N'DiscrepancyPct', N'decimal', 5, 9, 4, 1),
    (N'DataQualityResult', 10, N'Passed', N'bit', 1, 1, 0, 0),
    (N'DataQualityResult', 11, N'Details', N'nvarchar', 2000, 0, 0, 1),
    (N'DataQualityResult', 12, N'CheckedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'RejectQuarantine', 1, N'QuarantineID', N'bigint', 8, 19, 0, 0),
    (N'RejectQuarantine', 2, N'BatchID', N'bigint', 8, 19, 0, 0),
    (N'RejectQuarantine', 3, N'SourceTable', N'varchar', 128, 0, 0, 0),
    (N'RejectQuarantine', 4, N'BusinessKey', N'varchar', 200, 0, 0, 0),
    (N'RejectQuarantine', 5, N'IssueType', N'varchar', 30, 0, 0, 0),
    (N'RejectQuarantine', 6, N'Severity', N'varchar', 15, 0, 0, 0),
    (N'RejectQuarantine', 7, N'Reason', N'nvarchar', 1000, 0, 0, 0),
    (N'RejectQuarantine', 8, N'PayloadFormat', N'varchar', 20, 0, 0, 0),
    (N'RejectQuarantine', 9, N'PayloadJson', N'nvarchar', -1, 0, 0, 1),
    (N'RejectQuarantine', 10, N'RawPayload', N'nvarchar', -1, 0, 0, 1),
    (N'RejectQuarantine', 11, N'PayloadUri', N'nvarchar', 1000, 0, 0, 1),
    (N'RejectQuarantine', 12, N'ResolutionStatus', N'varchar', 20, 0, 0, 0),
    (N'RejectQuarantine', 13, N'ResolutionNotes', N'nvarchar', 1000, 0, 0, 1),
    (N'RejectQuarantine', 14, N'CreatedAtUtc', N'datetime2', 7, 23, 3, 0),
    (N'RejectQuarantine', 15, N'ResolvedAtUtc', N'datetime2', 7, 23, 3, 1),
    (N'RejectQuarantine', 16, N'ResolvedBy', N'nvarchar', 256, 0, 0, 1);

;WITH ActualCols AS (
    SELECT t.name COLLATE DATABASE_DEFAULT AS [TableName],
           c.column_id AS [ColOrd],
           c.name COLLATE DATABASE_DEFAULT AS [ColName],
           ty.name COLLATE DATABASE_DEFAULT AS [BaseType],
           c.max_length AS [MaxLen],
           c.precision AS [Prec],
           c.scale AS [Scale],
           c.is_nullable AS [IsNullable]
    FROM sys.columns c
    JOIN sys.tables t ON t.object_id = c.object_id
    JOIN sys.schemas s ON s.schema_id = t.schema_id
    JOIN sys.types ty ON ty.user_type_id = c.user_type_id
    WHERE s.name = N'ctl'
), ColDiffs AS (
    SELECT N'COLUMN_DRIFT' AS [DriftType],
           COALESCE(e.[TableName], a.[TableName]) AS [TableName],
           COALESCE(e.[ColName], a.[ColName]) AS [ColName],
           e.[ColOrd] AS [ExpOrd], a.[ColOrd] AS [ActOrd],
           e.[BaseType] AS [ExpType], a.[BaseType] AS [ActType],
           e.[MaxLen] AS [ExpLen], a.[MaxLen] AS [ActLen],
           e.[Prec] AS [ExpPrec], a.[Prec] AS [ActPrec],
           e.[Scale] AS [ExpScale], a.[Scale] AS [ActScale],
           e.[IsNullable] AS [ExpNull], a.[IsNullable] AS [ActNull]
    FROM @ExpectedCols e
    FULL OUTER JOIN ActualCols a
      ON a.[TableName] = e.[TableName] AND a.[ColName] = e.[ColName]
    WHERE e.[ColName] IS NULL OR a.[ColName] IS NULL
       OR e.[ColOrd] <> a.[ColOrd] OR e.[BaseType] <> a.[BaseType]
       OR e.[MaxLen] <> a.[MaxLen] OR e.[Prec] <> a.[Prec]
       OR e.[Scale] <> a.[Scale] OR e.[IsNullable] <> a.[IsNullable]
)
SELECT * FROM ColDiffs;
SELECT @Issues += (
    SELECT COUNT(*)
    FROM @ExpectedCols e
    FULL OUTER JOIN (
        SELECT t.name COLLATE DATABASE_DEFAULT AS [TableName], c.column_id AS [ColOrd],
               c.name COLLATE DATABASE_DEFAULT AS [ColName], ty.name COLLATE DATABASE_DEFAULT AS [BaseType],
               c.max_length AS [MaxLen], c.precision AS [Prec], c.scale AS [Scale], c.is_nullable AS [IsNullable]
        FROM sys.columns c JOIN sys.tables t ON t.object_id = c.object_id
        JOIN sys.schemas s ON s.schema_id = t.schema_id JOIN sys.types ty ON ty.user_type_id = c.user_type_id
        WHERE s.name = N'ctl'
    ) a ON a.[TableName] = e.[TableName] AND a.[ColName] = e.[ColName]
    WHERE e.[ColName] IS NULL OR a.[ColName] IS NULL
       OR e.[ColOrd] <> a.[ColOrd] OR e.[BaseType] <> a.[BaseType]
       OR e.[MaxLen] <> a.[MaxLen] OR e.[Prec] <> a.[Prec]
       OR e.[Scale] <> a.[Scale] OR e.[IsNullable] <> a.[IsNullable]
);

/* --- 3. PK & UQ ordered key columns validation --- */
DECLARE @ExpectedKeys TABLE ([TableName] SYSNAME, [KeyType] VARCHAR(4), [KeyName] SYSNAME, [KeyCols] NVARCHAR(400));
INSERT INTO @ExpectedKeys VALUES
    (N'Pipeline', 'PK', N'PK_Pipeline', N'PipelineID ASC'),
    (N'BatchRun', 'PK', N'PK_BatchRun', N'BatchID ASC'),
    (N'Watermark', 'PK', N'PK_Watermark', N'WatermarkID ASC'),
    (N'DataQualityResult', 'PK', N'PK_DataQualityResult', N'ResultID ASC'),
    (N'RejectQuarantine', 'PK', N'PK_RejectQuarantine', N'QuarantineID ASC'),
    (N'Pipeline', 'UQ', N'UQ_Pipeline_Code', N'PipelineCode ASC'),
    (N'Pipeline', 'UQ', N'UQ_Pipeline_Name', N'PipelineName ASC'),
    (N'BatchRun', 'UQ', N'UQ_BatchRun_RunGuid', N'RunGuid ASC'),
    (N'BatchRun', 'UQ', N'UQ_BatchRun_BatchAndPipeline', N'BatchID ASC, PipelineID ASC'),
    (N'Watermark', 'UQ', N'UQ_Watermark_SourceObject', N'SourceDatabase ASC, SourceSchema ASC, SourceTable ASC');

;WITH ActualKeys AS (
    SELECT t.name COLLATE DATABASE_DEFAULT AS [TableName],
           kc.type COLLATE DATABASE_DEFAULT AS [KeyType],
           kc.name COLLATE DATABASE_DEFAULT AS [KeyName],
           STRING_AGG(CONCAT(c.name COLLATE DATABASE_DEFAULT, N' ', CASE WHEN ic.is_descending_key = 1 THEN N'DESC' ELSE N'ASC' END), N', ')
               WITHIN GROUP (ORDER BY ic.key_ordinal) AS [KeyCols]
    FROM sys.key_constraints kc
    JOIN sys.tables t ON t.object_id = kc.parent_object_id
    JOIN sys.schemas s ON s.schema_id = t.schema_id
    JOIN sys.index_columns ic ON ic.object_id = kc.parent_object_id AND ic.index_id = kc.unique_index_id
    JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
    WHERE s.name = N'ctl'
    GROUP BY t.name, kc.type, kc.name
)
SELECT N'KEY_DRIFT' AS [DriftType], e.[KeyName] AS [ExpectedKey], a.[KeyName] AS [ActualKey], e.[KeyCols] AS [ExpectedCols], a.[KeyCols] AS [ActualCols]
FROM @ExpectedKeys e FULL OUTER JOIN ActualKeys a
  ON a.[TableName] = e.[TableName] AND a.[KeyType] = e.[KeyType] AND a.[KeyName] = e.[KeyName]
WHERE e.[KeyName] IS NULL OR a.[KeyName] IS NULL OR e.[KeyCols] <> a.[KeyCols];

SELECT @Issues += (
    SELECT COUNT(*)
    FROM @ExpectedKeys e
    FULL OUTER JOIN (
        SELECT t.name COLLATE DATABASE_DEFAULT AS [TableName], kc.type COLLATE DATABASE_DEFAULT AS [KeyType],
               kc.name COLLATE DATABASE_DEFAULT AS [KeyName],
               STRING_AGG(CONCAT(c.name COLLATE DATABASE_DEFAULT, N' ', CASE WHEN ic.is_descending_key = 1 THEN N'DESC' ELSE N'ASC' END), N', ')
                   WITHIN GROUP (ORDER BY ic.key_ordinal) AS [KeyCols]
        FROM sys.key_constraints kc JOIN sys.tables t ON t.object_id = kc.parent_object_id
        JOIN sys.schemas s ON s.schema_id = t.schema_id
        JOIN sys.index_columns ic ON ic.object_id = kc.parent_object_id AND ic.index_id = kc.unique_index_id
        JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
        WHERE s.name = N'ctl' GROUP BY t.name, kc.type, kc.name
    ) a ON a.[TableName] = e.[TableName] AND a.[KeyType] = e.[KeyType] AND a.[KeyName] = e.[KeyName]
    WHERE e.[KeyName] IS NULL OR a.[KeyName] IS NULL OR e.[KeyCols] <> a.[KeyCols]
);

/* --- 4. FK definitions, ordered column pairs, and trust validation --- */
DECLARE @ExpectedFks TABLE ([TableName] SYSNAME, [FkName] SYSNAME, [RefTable] SYSNAME, [ColPairs] NVARCHAR(400));
INSERT INTO @ExpectedFks VALUES
    (N'BatchRun', N'FK_BatchRun_Pipeline', N'ctl.Pipeline', N'PipelineID->PipelineID'),
    (N'BatchRun', N'FK_BatchRun_RetryOfBatch', N'ctl.BatchRun', N'RetryOfBatchID->BatchID, PipelineID->PipelineID'),
    (N'Watermark', N'FK_Watermark_Pipeline', N'ctl.Pipeline', N'PipelineID->PipelineID'),
    (N'Watermark', N'FK_Watermark_LastReconciledBatch', N'ctl.BatchRun', N'LastReconciledBatchID->BatchID'),
    (N'DataQualityResult', N'FK_DataQualityResult_BatchRun', N'ctl.BatchRun', N'BatchID->BatchID'),
    (N'RejectQuarantine', N'FK_RejectQuarantine_BatchRun', N'ctl.BatchRun', N'BatchID->BatchID');

;WITH ActualFks AS (
    SELECT pt.name COLLATE DATABASE_DEFAULT AS [TableName],
           fk.name COLLATE DATABASE_DEFAULT AS [FkName],
           (rs.name + N'.' + rt.name) COLLATE DATABASE_DEFAULT AS [RefTable],
           STRING_AGG(CONCAT(pc.name COLLATE DATABASE_DEFAULT, N'->', rc.name COLLATE DATABASE_DEFAULT), N', ')
               WITHIN GROUP (ORDER BY fkc.constraint_column_id) AS [ColPairs],
           fk.is_disabled, fk.is_not_trusted
    FROM sys.foreign_keys fk
    JOIN sys.tables pt ON pt.object_id = fk.parent_object_id
    JOIN sys.schemas ps ON ps.schema_id = pt.schema_id
    JOIN sys.tables rt ON rt.object_id = fk.referenced_object_id
    JOIN sys.schemas rs ON rs.schema_id = rt.schema_id
    JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
    JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
    JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
    WHERE ps.name = N'ctl'
    GROUP BY pt.name, fk.name, rs.name, rt.name, fk.is_disabled, fk.is_not_trusted
)
SELECT N'FK_DRIFT' AS [DriftType], e.[FkName], e.[RefTable] AS [ExpRef], a.[RefTable] AS [ActRef], e.[ColPairs] AS [ExpPairs], a.[ColPairs] AS [ActPairs], a.is_disabled, a.is_not_trusted
FROM @ExpectedFks e FULL OUTER JOIN ActualFks a ON a.[TableName] = e.[TableName] AND a.[FkName] = e.[FkName]
WHERE e.[FkName] IS NULL OR a.[FkName] IS NULL OR e.[RefTable] <> a.[RefTable] OR e.[ColPairs] <> a.[ColPairs] OR a.is_disabled = 1 OR a.is_not_trusted = 1;

SELECT @Issues += (
    SELECT COUNT(*)
    FROM @ExpectedFks e
    FULL OUTER JOIN (
        SELECT pt.name COLLATE DATABASE_DEFAULT AS [TableName], fk.name COLLATE DATABASE_DEFAULT AS [FkName],
               (rs.name + N'.' + rt.name) COLLATE DATABASE_DEFAULT AS [RefTable],
               STRING_AGG(CONCAT(pc.name COLLATE DATABASE_DEFAULT, N'->', rc.name COLLATE DATABASE_DEFAULT), N', ')
                   WITHIN GROUP (ORDER BY fkc.constraint_column_id) AS [ColPairs],
               fk.is_disabled, fk.is_not_trusted
        FROM sys.foreign_keys fk JOIN sys.tables pt ON pt.object_id = fk.parent_object_id
        JOIN sys.schemas ps ON ps.schema_id = pt.schema_id JOIN sys.tables rt ON rt.object_id = fk.referenced_object_id
        JOIN sys.schemas rs ON rs.schema_id = rt.schema_id JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
        JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id AND pc.column_id = fkc.parent_column_id
        JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
        WHERE ps.name = N'ctl' GROUP BY pt.name, fk.name, rs.name, rt.name, fk.is_disabled, fk.is_not_trusted
    ) a ON a.[TableName] = e.[TableName] AND a.[FkName] = e.[FkName]
    WHERE e.[FkName] IS NULL OR a.[FkName] IS NULL OR e.[RefTable] <> a.[RefTable] OR e.[ColPairs] <> a.[ColPairs] OR a.is_disabled = 1 OR a.is_not_trusted = 1
);

/* --- 5. CHECK constraints (names, trust, and normalized token comparison) --- */
DECLARE @ExpectedChecks TABLE ([TableName] SYSNAME, [CkName] SYSNAME, [NormExpr] NVARCHAR(MAX));
INSERT INTO @ExpectedChecks VALUES
    (N'Pipeline', N'CK_Pipeline_Code_NotBlank', N'LENLTRIMRTRIMPIPELINECODE>0'),
    (N'Pipeline', N'CK_Pipeline_TargetLayer', N'TARGETLAYER=''ORCHESTRATION''ORTARGETLAYER=''MART''ORTARGETLAYER=''SNAPSHOT''ORTARGETLAYER=''FACT''ORTARGETLAYER=''DIMENSION''ORTARGETLAYER=''STAGING'''),
    (N'Pipeline', N'CK_Pipeline_SourceDatabase_NotBlank', N'LENLTRIMRTRIMSOURCEDATABASE>0'),
    (N'Pipeline', N'CK_Pipeline_TargetDatabase_NotBlank', N'LENLTRIMRTRIMTARGETDATABASE>0'),
    (N'BatchRun', N'CK_BatchRun_SourceDatabase_NotBlank', N'LENLTRIMRTRIMSOURCEDATABASE>0'),
    (N'BatchRun', N'CK_BatchRun_TargetDatabase_NotBlank', N'LENLTRIMRTRIMTARGETDATABASE>0'),
    (N'BatchRun', N'CK_BatchRun_NoSelfRetry', N'RETRYOFBATCHIDISNULLORRETRYOFBATCHID<>BATCHID'),
    (N'BatchRun', N'CK_BatchRun_RetryRequiresRef', N'TRIGGERSOURCE<>''RETRY''ORRETRYOFBATCHIDISNOTNULL'),
    (N'BatchRun', N'CK_BatchRun_Status', N'STATUS=''CANCELLED''ORSTATUS=''FAILED''ORSTATUS=''SUCCEEDED''ORSTATUS=''RUNNING'''),
    (N'BatchRun', N'CK_BatchRun_TriggerSource', N'TRIGGERSOURCE=''TEST''ORTRIGGERSOURCE=''BACKFILL''ORTRIGGERSOURCE=''RETRY''ORTRIGGERSOURCE=''SCHEDULED''ORTRIGGERSOURCE=''MANUAL'''),
    (N'BatchRun', N'CK_BatchRun_TimestampOrder', N'ENDEDATUTCISNULLORENDEDATUTC>=STARTEDATUTC'),
    (N'BatchRun', N'CK_BatchRun_StatusEndTime', N'STATUS=''RUNNING''ANDENDEDATUTCISNULLORSTATUS=''CANCELLED''ORSTATUS=''FAILED''ORSTATUS=''SUCCEEDED''ANDENDEDATUTCISNOTNULL'),
    (N'BatchRun', N'CK_BatchRun_StagingRetention', N'STATUS=''SUCCEEDED''ANDSTAGINGRETAINEDUNTILUTCISNOTNULLANDSTAGINGRETAINEDUNTILUTC>=ENDEDATUTCORSTATUS=''CANCELLED''ORSTATUS=''FAILED''ORSTATUS=''RUNNING''ANDSTAGINGRETAINEDUNTILUTCISNULL'),
    (N'BatchRun', N'CK_BatchRun_RowCounts_NonNegative', N'ROWSEXTRACTED>=0ANDROWSSTAGED>=0ANDROWSINSERTED>=0ANDROWSUPDATED>=0ANDROWSREJECTED>=0'),
    (N'Watermark', N'CK_Watermark_SourceDatabase_NotBlank', N'LENLTRIMRTRIMSOURCEDATABASE>0'),
    (N'Watermark', N'CK_Watermark_SourceSchema_NotBlank', N'LENLTRIMRTRIMSOURCESCHEMA>0'),
    (N'Watermark', N'CK_Watermark_SourceTable_NotBlank', N'LENLTRIMRTRIMSOURCETABLE>0'),
    (N'Watermark', N'CK_Watermark_ExtractionStrategy', N'EXTRACTIONSTRATEGY=''MONOTONIC_PK''OREXTRACTIONSTRATEGY=''COMPOSITE_TS_PK''OREXTRACTIONSTRATEGY=''FULL_HASH'''),
    (N'Watermark', N'CK_Watermark_LookbackSeconds', N'LOOKBACKSECONDS>=0'),
    (N'Watermark', N'CK_Watermark_StrategyColumns', N'EXTRACTIONSTRATEGY=''FULL_HASH''OREXTRACTIONSTRATEGY=''COMPOSITE_TS_PK''ANDPRIMARYWATERMARKCOLISNOTNULLANDSECONDARYKEYCOLISNOTNULLOREXTRACTIONSTRATEGY=''MONOTONIC_PK''ANDSECONDARYKEYCOLISNOTNULL'),
    (N'Watermark', N'CK_Watermark_ReconciledBatchRequired', N'LASTWATERMARKUTCISNULLANDLASTSECONDARYKEYISNULLORLASTRECONCILEDBATCHIDISNOTNULL'),
    (N'DataQualityResult', N'CK_DataQualityResult_Severity', N'SEVERITY=''CRITICAL''ORSEVERITY=''ERROR''ORSEVERITY=''WARNING''ORSEVERITY=''INFO'''),
    (N'DataQualityResult', N'CK_DataQualityResult_RuleCode_NotBlank', N'LENLTRIMRTRIMRULECODE>0'),
    (N'DataQualityResult', N'CK_DataQualityResult_DiscrepancyPct', N'DISCREPANCYPCTISNULLORDISCREPANCYPCT>=0'),
    (N'RejectQuarantine', N'CK_RejectQuarantine_IssueType', N'ISSUETYPE=''LATEARRIVING''ORISSUETYPE=''DUPLICATEKEY''ORISSUETYPE=''ORPHANFK''ORISSUETYPE=''COREDISAPPEARANCE''ORISSUETYPE=''DQVIOLATION'''),
    (N'RejectQuarantine', N'CK_RejectQuarantine_Severity', N'SEVERITY=''CRITICAL''ORSEVERITY=''ERROR''ORSEVERITY=''WARNING'''),
    (N'RejectQuarantine', N'CK_RejectQuarantine_PayloadFormat', N'PAYLOADFORMAT=''EXTERNALURI''ORPAYLOADFORMAT=''RAWTEXT''ORPAYLOADFORMAT=''JSON'''),
    (N'RejectQuarantine', N'CK_RejectQuarantine_PayloadJson', N'PAYLOADJSONISNULLORISJSONPAYLOADJSON=1'),
    (N'RejectQuarantine', N'CK_RejectQuarantine_PayloadStorage', N'PAYLOADFORMAT=''JSON''ANDPAYLOADJSONISNOTNULLANDRAWPAYLOADISNULLANDPAYLOADURIISNULLORPAYLOADFORMAT=''RAWTEXT''ANDRAWPAYLOADISNOTNULLANDPAYLOADJSONISNULLANDPAYLOADURIISNULLORPAYLOADFORMAT=''EXTERNALURI''ANDPAYLOADURIISNOTNULLANDLENLTRIMRTRIMPAYLOADURI>0ANDPAYLOADJSONISNULLANDRAWPAYLOADISNULL'),
    (N'RejectQuarantine', N'CK_RejectQuarantine_ResolutionStatus', N'RESOLUTIONSTATUS=''IGNORED''ORRESOLUTIONSTATUS=''RESOLVED''ORRESOLUTIONSTATUS=''OPEN'''),
    (N'RejectQuarantine', N'CK_RejectQuarantine_ResolutionTime', N'RESOLUTIONSTATUS=''OPEN''ANDRESOLVEDATUTCISNULLANDRESOLVEDBYISNULLORRESOLUTIONSTATUS=''IGNORED''ORRESOLUTIONSTATUS=''RESOLVED''ANDRESOLVEDATUTCISNOTNULLANDRESOLVEDATUTC>=CREATEDATUTCANDRESOLVEDBYISNOTNULLANDLENLTRIMRTRIMRESOLVEDBY>0');

;WITH ActualChecks AS (
    SELECT t.name COLLATE DATABASE_DEFAULT AS [TableName],
           ck.name COLLATE DATABASE_DEFAULT AS [CkName],
           UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ck.definition COLLATE DATABASE_DEFAULT, N' ', N''), N'(', N''), N')', N''), N'[', N''), N']', N''), NCHAR(13)+NCHAR(10), N'')) AS [NormExpr],
           ck.is_disabled, ck.is_not_trusted
    FROM sys.check_constraints ck
    JOIN sys.tables t ON t.object_id = ck.parent_object_id
    JOIN sys.schemas s ON s.schema_id = t.schema_id
    WHERE s.name = N'ctl'
)
SELECT N'CHECK_DRIFT' AS [DriftType], e.[CkName], e.[NormExpr] AS [ExpNorm], a.[NormExpr] AS [ActNorm], a.is_disabled, a.is_not_trusted
FROM @ExpectedChecks e FULL OUTER JOIN ActualChecks a ON a.[TableName] = e.[TableName] AND a.[CkName] = e.[CkName]
WHERE e.[CkName] IS NULL OR a.[CkName] IS NULL OR a.is_disabled = 1 OR a.is_not_trusted = 1
   OR REPLACE(REPLACE(a.[NormExpr], NCHAR(10), N''), NCHAR(9), N'') <> e.[NormExpr];

SELECT @Issues += (
    SELECT COUNT(*)
    FROM @ExpectedChecks e
    FULL OUTER JOIN (
        SELECT t.name COLLATE DATABASE_DEFAULT AS [TableName], ck.name COLLATE DATABASE_DEFAULT AS [CkName],
               UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ck.definition COLLATE DATABASE_DEFAULT, N' ', N''), N'(', N''), N')', N''), N'[', N''), N']', N''), NCHAR(13)+NCHAR(10), N'')) AS [NormExpr],
               ck.is_disabled, ck.is_not_trusted
        FROM sys.check_constraints ck JOIN sys.tables t ON t.object_id = ck.parent_object_id
        JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = N'ctl'
    ) a ON a.[TableName] = e.[TableName] AND a.[CkName] = e.[CkName]
    WHERE e.[CkName] IS NULL OR a.[CkName] IS NULL OR a.is_disabled = 1 OR a.is_not_trusted = 1
       OR REPLACE(REPLACE(a.[NormExpr], NCHAR(10), N''), NCHAR(9), N'') <> e.[NormExpr]
);

/* --- 6. DEFAULT constraints (names, column, and normalized expression) --- */
DECLARE @ExpectedDefaults TABLE ([TableName] SYSNAME, [ColName] SYSNAME, [DfName] SYSNAME, [NormExpr] NVARCHAR(400));
INSERT INTO @ExpectedDefaults VALUES
    (N'Pipeline', N'IsEnabled', N'DF_Pipeline_IsEnabled', N'1'),
    (N'Pipeline', N'CreatedAtUtc', N'DF_Pipeline_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'Pipeline', N'ModifiedAtUtc', N'DF_Pipeline_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'BatchRun', N'RunGuid', N'DF_BatchRun_RunGuid', N'NEWID'),
    (N'BatchRun', N'Status', N'DF_BatchRun_Status', N'''RUNNING'''),
    (N'BatchRun', N'TriggerSource', N'DF_BatchRun_TriggerSource', N'''MANUAL'''),
    (N'BatchRun', N'StartedAtUtc', N'DF_BatchRun_StartedAtUtc', N'SYSUTCDATETIME'),
    (N'BatchRun', N'RowsExtracted', N'DF_BatchRun_RowsExtracted', N'0'),
    (N'BatchRun', N'RowsStaged', N'DF_BatchRun_RowsStaged', N'0'),
    (N'BatchRun', N'RowsInserted', N'DF_BatchRun_RowsInserted', N'0'),
    (N'BatchRun', N'RowsUpdated', N'DF_BatchRun_RowsUpdated', N'0'),
    (N'BatchRun', N'RowsRejected', N'DF_BatchRun_RowsRejected', N'0'),
    (N'BatchRun', N'HostName', N'DF_BatchRun_HostName', N'HOST_NAME'),
    (N'BatchRun', N'ExecutedBy', N'DF_BatchRun_ExecutedBy', N'ORIGINAL_LOGIN'),
    (N'BatchRun', N'CreatedAtUtc', N'DF_BatchRun_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'BatchRun', N'ModifiedAtUtc', N'DF_BatchRun_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'Watermark', N'LookbackSeconds', N'DF_Watermark_LookbackSeconds', N'300'),
    (N'Watermark', N'IsActive', N'DF_Watermark_IsActive', N'1'),
    (N'Watermark', N'CreatedAtUtc', N'DF_Watermark_CreatedAtUtc', N'SYSUTCDATETIME'),
    (N'Watermark', N'ModifiedAtUtc', N'DF_Watermark_ModifiedAtUtc', N'SYSUTCDATETIME'),
    (N'DataQualityResult', N'CheckedAtUtc', N'DF_DataQualityResult_CheckedAtUtc', N'SYSUTCDATETIME'),
    (N'RejectQuarantine', N'PayloadFormat', N'DF_RejectQuarantine_PayloadFormat', N'''JSON'''),
    (N'RejectQuarantine', N'ResolutionStatus', N'DF_RejectQuarantine_ResolutionStatus', N'''OPEN'''),
    (N'RejectQuarantine', N'CreatedAtUtc', N'DF_RejectQuarantine_CreatedAtUtc', N'SYSUTCDATETIME');

;WITH ActualDefaults AS (
    SELECT t.name COLLATE DATABASE_DEFAULT AS [TableName],
           c.name COLLATE DATABASE_DEFAULT AS [ColName],
           dc.name COLLATE DATABASE_DEFAULT AS [DfName],
           UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(dc.definition COLLATE DATABASE_DEFAULT, N' ', N''), N'(', N''), N')', N''), N'[', N''), N']', N'')) AS [NormExpr]
    FROM sys.default_constraints dc
    JOIN sys.tables t ON t.object_id = dc.parent_object_id
    JOIN sys.schemas s ON s.schema_id = t.schema_id
    JOIN sys.columns c ON c.object_id = dc.parent_object_id AND c.column_id = dc.parent_column_id
    WHERE s.name = N'ctl'
)
SELECT N'DEFAULT_DRIFT' AS [DriftType], e.[DfName], e.[ColName] AS [ExpCol], a.[ColName] AS [ActCol], e.[NormExpr] AS [ExpNorm], a.[NormExpr] AS [ActNorm]
FROM @ExpectedDefaults e FULL OUTER JOIN ActualDefaults a ON a.[TableName] = e.[TableName] AND a.[DfName] = e.[DfName]
WHERE e.[DfName] IS NULL OR a.[DfName] IS NULL OR e.[ColName] <> a.[ColName] OR e.[NormExpr] <> a.[NormExpr];

SELECT @Issues += (
    SELECT COUNT(*)
    FROM @ExpectedDefaults e
    FULL OUTER JOIN (
        SELECT t.name COLLATE DATABASE_DEFAULT AS [TableName], c.name COLLATE DATABASE_DEFAULT AS [ColName],
               dc.name COLLATE DATABASE_DEFAULT AS [DfName],
               UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(dc.definition COLLATE DATABASE_DEFAULT, N' ', N''), N'(', N''), N')', N''), N'[', N''), N']', N'')) AS [NormExpr]
        FROM sys.default_constraints dc JOIN sys.tables t ON t.object_id = dc.parent_object_id
        JOIN sys.schemas s ON s.schema_id = t.schema_id
        JOIN sys.columns c ON c.object_id = dc.parent_object_id AND c.column_id = dc.parent_column_id
        WHERE s.name = N'ctl'
    ) a ON a.[TableName] = e.[TableName] AND a.[DfName] = e.[DfName]
    WHERE e.[DfName] IS NULL OR a.[DfName] IS NULL OR e.[ColName] <> a.[ColName] OR e.[NormExpr] <> a.[NormExpr]
);

/* --- 7. Nonclustered indexes (keys, direction, INCLUDE, uniqueness, filter) --- */
DECLARE @ExpectedIx TABLE ([TableName] SYSNAME, [IxName] SYSNAME, [IsUnique] BIT, [KeyCols] NVARCHAR(400), [IncCols] NVARCHAR(400), [NormFilter] NVARCHAR(400));
INSERT INTO @ExpectedIx VALUES
    (N'Pipeline', N'IX_Pipeline_TargetLayer_Enabled', 0, N'TargetLayer ASC, IsEnabled ASC', N'PipelineCode, SourceDatabase, TargetDatabase', N''),
    (N'BatchRun', N'IX_BatchRun_PipelineID_StartedAtUtc', 0, N'PipelineID ASC, StartedAtUtc DESC', N'Status, EndedAtUtc, RowsInserted, RowsUpdated, RowsRejected', N''),
    (N'BatchRun', N'IX_BatchRun_Status_StartedAtUtc', 0, N'Status ASC, StartedAtUtc DESC', N'PipelineID, TargetDatabase, ErrorCode', N''),
    (N'BatchRun', N'IX_BatchRun_RetryOfBatchID', 0, N'RetryOfBatchID ASC', N'', N'RETRYOFBATCHIDISNOTNULL'),
    (N'BatchRun', N'IX_BatchRun_StagingPurge', 0, N'StagingRetainedUntilUtc ASC', N'', N'STAGINGRETAINEDUNTILUTCISNOTNULLANDSTATUS=''SUCCEEDED'''),
    (N'Watermark', N'IX_Watermark_LastReconciledBatchID', 0, N'LastReconciledBatchID ASC', N'', N'LASTRECONCILEDBATCHIDISNOTNULL'),
    (N'Watermark', N'IX_Watermark_PipelineID', 0, N'PipelineID ASC, IsActive ASC', N'SourceDatabase, SourceSchema, SourceTable, ExtractionStrategy', N''),
    (N'DataQualityResult', N'IX_DataQualityResult_BatchID_Passed', 0, N'BatchID ASC, Passed ASC, Severity ASC', N'RuleCode, TargetObject, DiscrepancyPct', N''),
    (N'DataQualityResult', N'IX_DataQualityResult_RuleCode_CheckedAt', 0, N'RuleCode ASC, CheckedAtUtc DESC', N'Passed, Severity, DiscrepancyPct', N''),
    (N'RejectQuarantine', N'IX_RejectQuarantine_Status_CreatedAt', 0, N'ResolutionStatus ASC, CreatedAtUtc DESC', N'SourceTable, IssueType, Severity, BusinessKey, PayloadFormat', N''),
    (N'RejectQuarantine', N'IX_RejectQuarantine_BatchID_IssueType', 0, N'BatchID ASC, IssueType ASC', N'SourceTable, Severity, ResolutionStatus, PayloadFormat', N'');

DECLARE @ActualIx TABLE
(
    [TableName]  SYSNAME       NOT NULL,
    [IxName]     SYSNAME       NOT NULL,
    [IsUnique]   BIT           NOT NULL,
    [KeyCols]    NVARCHAR(400) NOT NULL,
    [IncCols]    NVARCHAR(400) NOT NULL,
    [NormFilter] NVARCHAR(400) NOT NULL
);

;WITH KeyAgg AS (
    SELECT ic.object_id,
           ic.index_id,
           STRING_AGG(
               CONCAT(
                   c.name COLLATE DATABASE_DEFAULT,
                   N' ',
                   CASE WHEN ic.is_descending_key = 1 THEN N'DESC' ELSE N'ASC' END
               ),
               N', '
           ) WITHIN GROUP (ORDER BY ic.key_ordinal) AS [KeyCols]
    FROM sys.index_columns ic
    JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
    JOIN sys.tables t ON t.object_id = ic.object_id
    JOIN sys.schemas s ON s.schema_id = t.schema_id
    WHERE s.name = N'ctl' AND ic.is_included_column = 0 AND ic.key_ordinal > 0
    GROUP BY ic.object_id, ic.index_id
),
IncAgg AS (
    SELECT ic.object_id,
           ic.index_id,
           STRING_AGG(c.name COLLATE DATABASE_DEFAULT, N', ')
               WITHIN GROUP (ORDER BY ic.index_column_id) AS [IncCols]
    FROM sys.index_columns ic
    JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
    JOIN sys.tables t ON t.object_id = ic.object_id
    JOIN sys.schemas s ON s.schema_id = t.schema_id
    WHERE s.name = N'ctl' AND ic.is_included_column = 1
    GROUP BY ic.object_id, ic.index_id
)
INSERT INTO @ActualIx ([TableName], [IxName], [IsUnique], [KeyCols], [IncCols], [NormFilter])
SELECT t.name COLLATE DATABASE_DEFAULT,
       i.name COLLATE DATABASE_DEFAULT,
       i.is_unique,
       ISNULL(k.[KeyCols], N''),
       ISNULL(inc.[IncCols], N''),
       UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(i.filter_definition COLLATE DATABASE_DEFAULT, N''), N' ', N''), N'(', N''), N')', N''), N'[', N''), N']', N''))
FROM sys.indexes i
JOIN sys.tables t ON t.object_id = i.object_id
JOIN sys.schemas s ON s.schema_id = t.schema_id
LEFT JOIN KeyAgg k ON k.object_id = i.object_id AND k.index_id = i.index_id
LEFT JOIN IncAgg inc ON inc.object_id = i.object_id AND inc.index_id = i.index_id
WHERE s.name = N'ctl' AND i.type = 2 AND i.is_primary_key = 0 AND i.is_unique_constraint = 0;

SELECT N'INDEX_DRIFT' AS [DriftType], e.[IxName], e.[KeyCols] AS [ExpKeys], a.[KeyCols] AS [ActKeys], e.[IncCols] AS [ExpInc], a.[IncCols] AS [ActInc], e.[NormFilter] AS [ExpFilter], a.[NormFilter] AS [ActFilter]
FROM @ExpectedIx e FULL OUTER JOIN @ActualIx a ON a.[TableName] = e.[TableName] AND a.[IxName] = e.[IxName]
WHERE e.[IxName] IS NULL OR a.[IxName] IS NULL OR e.[IsUnique] <> a.[IsUnique]
   OR e.[KeyCols] <> a.[KeyCols] OR e.[IncCols] <> a.[IncCols] OR e.[NormFilter] <> a.[NormFilter];

SELECT @Issues += (
    SELECT COUNT(*)
    FROM @ExpectedIx e FULL OUTER JOIN @ActualIx a ON a.[TableName] = e.[TableName] AND a.[IxName] = e.[IxName]
    WHERE e.[IxName] IS NULL OR a.[IxName] IS NULL OR e.[IsUnique] <> a.[IsUnique]
       OR e.[KeyCols] <> a.[KeyCols] OR e.[IncCols] <> a.[IncCols] OR e.[NormFilter] <> a.[NormFilter]
);

/* --- 8. Stored procedure presence & key enforcement markers --- */
DECLARE @ProcDef NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID(N'[ctl].[usp_AdvanceWatermark]', N'P'));
IF @ProcDef IS NULL
BEGIN
    PRINT N'PROC_DRIFT: [ctl].[usp_AdvanceWatermark] is missing.';
    SET @Issues += 1;
END
ELSE IF @ProcDef NOT LIKE N'%UPDLOCK%'
     OR @ProcDef NOT LIKE N'%HOLDLOCK%'
     OR @ProcDef NOT LIKE N'%Succeeded%'
     OR @ProcDef NOT LIKE N'%DataQualityResult%'
     OR @ProcDef NOT LIKE N'%THROW 53007%'
     OR @ProcDef NOT LIKE N'%ROLLBACK TRANSACTION%'
     OR @ProcDef NOT LIKE N'%@NewSecondaryKey < ISNULL(@CurSecondaryKey%'
BEGIN
    PRINT N'PROC_DRIFT: [ctl].[usp_AdvanceWatermark] is missing required enforcement markers (including composite tie-break check).';
    SET @Issues += 1;
END;

IF @Issues > 0
BEGIN
    DECLARE @FailMsg NVARCHAR(200) =
        N'Control Database Verification FAILED with ' + CAST(@Issues AS NVARCHAR(20)) + N' drift issue(s).';
    THROW 50050, @FailMsg, 1;
END;

PRINT N'=== Control Database Verification PASSED (0 drift issues in DE_FOOD_CONTROL) ===';
GO
