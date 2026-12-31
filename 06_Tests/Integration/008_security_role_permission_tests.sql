/*
    Integration Test : 008_security_role_permission_tests.sql
    Target Databases : DE_FOOD_CONTROL_TEST or DE_FOOD_DW_TEST ONLY (strictly read-only metadata test)
    Purpose          : Verifies exact effective permissions granted to custom ETL roles without
                       creating any SQL logins, database users, or passwords:
                         - In DE_FOOD_CONTROL_TEST: verifies [rl_etl_control_writer] has the exact
                           10 approved grants, ZERO INSERT/UPDATE/DELETE on [ctl].[Watermark],
                           ZERO DELETE on any table, and ZERO fixed-role memberships.
                         - In DE_FOOD_DW_TEST: verifies [rl_etl_dw_writer] has the exact 5 approved
                           schema grants (SELECT/INSERT on stg; SELECT/INSERT/UPDATE on dw),
                           ZERO DELETE/ALTER/CONTROL grants, and ZERO fixed-role memberships.
                       Throws 50070 on any missing, extra, or forbidden grant.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;

DECLARE @Db SYSNAME = DB_NAME();
IF @Db NOT IN (N'DE_FOOD_CONTROL_TEST', N'DE_FOOD_DW_TEST')
    THROW 50003, 'SAFETY ABORT: 008_security_role_permission_tests.sql targets DE_FOOD_CONTROL_TEST or DE_FOOD_DW_TEST only.', 1;

DECLARE @Issues INT = 0;

IF @Db = N'DE_FOOD_CONTROL_TEST'
BEGIN
    IF DATABASE_PRINCIPAL_ID(N'rl_etl_control_writer') IS NULL
        THROW 50070, 'FAIL: Role [rl_etl_control_writer] does not exist in DE_FOOD_CONTROL_TEST.', 1;

    /* 1. Verify zero fixed-role memberships (no db_owner / db_ddladmin / db_datawriter) */
    IF EXISTS (
        SELECT 1
        FROM sys.database_role_members rm
        JOIN sys.database_principals m ON m.principal_id = rm.member_principal_id
        WHERE m.name = N'rl_etl_control_writer'
    )
    BEGIN
        PRINT N'FAIL: [rl_etl_control_writer] has unexpected role membership.';
        SET @Issues += 1;
    END;

    /* 2. Exact expected grant set (10 grants) */
    DECLARE @ExpCtl TABLE ([TargetObj] NVARCHAR(260), [Perm] NVARCHAR(128));
    INSERT INTO @ExpCtl VALUES
        (N'ctl.Pipeline',            N'SELECT'),
        (N'ctl.Watermark',           N'SELECT'),
        (N'ctl.BatchRun',            N'SELECT'),
        (N'ctl.BatchRun',            N'INSERT'),
        (N'ctl.BatchRun',            N'UPDATE'),
        (N'ctl.DataQualityResult',   N'SELECT'),
        (N'ctl.DataQualityResult',   N'INSERT'),
        (N'ctl.RejectQuarantine',    N'SELECT'),
        (N'ctl.RejectQuarantine',    N'INSERT'),
        (N'ctl.usp_AdvanceWatermark',N'EXECUTE');

    DECLARE @ActCtl TABLE ([TargetObj] NVARCHAR(260), [Perm] NVARCHAR(128));
    INSERT INTO @ActCtl
    SELECT OBJECT_SCHEMA_NAME(p.major_id) + N'.' + OBJECT_NAME(p.major_id), p.permission_name
    FROM sys.database_permissions p
    JOIN sys.database_principals dp ON dp.principal_id = p.grantee_principal_id
    WHERE dp.name = N'rl_etl_control_writer'
      AND p.state_desc = N'GRANT';

    SELECT N'CTL_PERM_DRIFT' AS [DriftType], e.[TargetObj] AS [ExpObj], e.[Perm] AS [ExpPerm], a.[TargetObj] AS [ActObj], a.[Perm] AS [ActPerm]
    FROM @ExpCtl e FULL OUTER JOIN @ActCtl a ON a.[TargetObj] = e.[TargetObj] AND a.[Perm] = e.[Perm]
    WHERE e.[Perm] IS NULL OR a.[Perm] IS NULL;

    SELECT @Issues += (
        SELECT COUNT(*) FROM @ExpCtl e FULL OUTER JOIN @ActCtl a ON a.[TargetObj] = e.[TargetObj] AND a.[Perm] = e.[Perm]
        WHERE e.[Perm] IS NULL OR a.[Perm] IS NULL
    );

    /* 3. Explicit forbidden-grant check on ctl.Watermark */
    IF EXISTS (SELECT 1 FROM @ActCtl WHERE [TargetObj] = N'ctl.Watermark' AND [Perm] IN (N'INSERT', N'UPDATE', N'DELETE', N'ALTER', N'CONTROL'))
    BEGIN
        PRINT N'FAIL: [rl_etl_control_writer] has forbidden write/DDL permission on ctl.Watermark.';
        SET @Issues += 1;
    END;
END
ELSE IF @Db = N'DE_FOOD_DW_TEST'
BEGIN
    IF DATABASE_PRINCIPAL_ID(N'rl_etl_dw_writer') IS NULL
        THROW 50070, 'FAIL: Role [rl_etl_dw_writer] does not exist in DE_FOOD_DW_TEST.', 1;

    /* 1. Verify zero fixed-role memberships */
    IF EXISTS (
        SELECT 1
        FROM sys.database_role_members rm
        JOIN sys.database_principals m ON m.principal_id = rm.member_principal_id
        WHERE m.name = N'rl_etl_dw_writer'
    )
    BEGIN
        PRINT N'FAIL: [rl_etl_dw_writer] has unexpected role membership.';
        SET @Issues += 1;
    END;

    /* 2. Exact expected schema grant set (5 grants) */
    DECLARE @ExpDw TABLE ([TargetSchema] SYSNAME, [Perm] NVARCHAR(128));
    INSERT INTO @ExpDw VALUES
        (N'stg', N'SELECT'),
        (N'stg', N'INSERT'),
        (N'dw',  N'SELECT'),
        (N'dw',  N'INSERT'),
        (N'dw',  N'UPDATE');

    DECLARE @ActDw TABLE ([TargetSchema] SYSNAME, [Perm] NVARCHAR(128));
    INSERT INTO @ActDw
    SELECT SCHEMA_NAME(p.major_id), p.permission_name
    FROM sys.database_permissions p
    JOIN sys.database_principals dp ON dp.principal_id = p.grantee_principal_id
    WHERE dp.name = N'rl_etl_dw_writer'
      AND p.class_desc = N'SCHEMA'
      AND p.state_desc = N'GRANT';

    SELECT N'DW_PERM_DRIFT' AS [DriftType], e.[TargetSchema] AS [ExpSchema], e.[Perm] AS [ExpPerm], a.[TargetSchema] AS [ActSchema], a.[Perm] AS [ActPerm]
    FROM @ExpDw e FULL OUTER JOIN @ActDw a ON a.[TargetSchema] = e.[TargetSchema] AND a.[Perm] = e.[Perm]
    WHERE e.[Perm] IS NULL OR a.[Perm] IS NULL;

    SELECT @Issues += (
        SELECT COUNT(*) FROM @ExpDw e FULL OUTER JOIN @ActDw a ON a.[TargetSchema] = e.[TargetSchema] AND a.[Perm] = e.[Perm]
        WHERE e.[Perm] IS NULL OR a.[Perm] IS NULL
    );

    /* 3. Verify zero non-schema or forbidden DELETE/DDL grants */
    IF EXISTS (
        SELECT 1
        FROM sys.database_permissions p
        JOIN sys.database_principals dp ON dp.principal_id = p.grantee_principal_id
        WHERE dp.name = N'rl_etl_dw_writer'
          AND (p.class_desc <> N'SCHEMA' OR p.permission_name IN (N'DELETE', N'ALTER', N'CONTROL', N'TAKE OWNERSHIP'))
    )
    BEGIN
        PRINT N'FAIL: [rl_etl_dw_writer] has unexpected non-schema or forbidden DELETE/DDL permission.';
        SET @Issues += 1;
    END;
END;

IF @Issues > 0
BEGIN
    DECLARE @Msg NVARCHAR(200) = N'008_security_role_permission_tests FAILED with ' + CAST(@Issues AS NVARCHAR(20)) + N' issue(s) in ' + @Db + N'.';
    THROW 50070, @Msg, 1;
END;

PRINT N'=== SECURITY ROLE PERMISSION TESTS PASSED (0 drift/forbidden grants in ' + @Db + N') ===';
GO
