/*
    Additive Migration : 004a_sales_add_order_line_uq.sql
    Target Database    : Existing database with [sales].[SalesOrder] and [sales].[SalesOrderLine]
    Purpose            : Atomically add composite unique constraints required by Logistics composite FKs (Option A):
                           1. [sales].[SalesOrder]     -> [UQ_SalesOrder_OrderCustomer] (SalesOrderID, CustomerID)
                           2. [sales].[SalesOrderLine] -> [UQ_SalesOrderLine_OrderAndLine] (SalesOrderID, SalesOrderLineID)
    Safety             : Atomic single-transaction (BEGIN TRAN / TRY / CATCH / ROLLBACK), idempotent &
                         non-destructive. Checks actual constraint definitions when a constraint name
                         already exists and throws explicitly on any mismatch (50046 / 50047).
                         No data deleted or modified; fails fast if prerequisite tables are missing (50045).
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

BEGIN TRY
    IF OBJECT_ID(N'[sales].[SalesOrder]', N'U') IS NULL
       OR OBJECT_ID(N'[sales].[SalesOrderLine]', N'U') IS NULL
    BEGIN
        THROW 50045, 'PREREQUISITE ABORT: [sales].[SalesOrder] and [sales].[SalesOrderLine] must exist before running 004a.', 1;
    END;

    BEGIN TRANSACTION;

    /* 1. [sales].[SalesOrder].[UQ_SalesOrder_OrderCustomer] (SalesOrderID ASC, CustomerID ASC) */
    IF NOT EXISTS (
        SELECT 1
        FROM sys.key_constraints kc
        WHERE kc.parent_object_id = OBJECT_ID(N'[sales].[SalesOrder]')
          AND kc.name = N'UQ_SalesOrder_OrderCustomer'
    )
    BEGIN
        ALTER TABLE [sales].[SalesOrder]
            ADD CONSTRAINT [UQ_SalesOrder_OrderCustomer]
                UNIQUE NONCLUSTERED ([SalesOrderID] ASC, [CustomerID] ASC);

        PRINT N'Added [UQ_SalesOrder_OrderCustomer] on [sales].[SalesOrder].';
    END
    ELSE
    BEGIN
        DECLARE @SoDef NVARCHAR(400);
        SELECT @SoDef =
            kc.type COLLATE DATABASE_DEFAULT + N'|' +
            i.type_desc COLLATE DATABASE_DEFAULT + N'|' +
            ISNULL(STRING_AGG(
                CAST(ic.key_ordinal AS NVARCHAR(5)) + N':' +
                c.name COLLATE DATABASE_DEFAULT + N':' +
                CAST(ic.is_descending_key AS NVARCHAR(1)),
                N','
            ) WITHIN GROUP (ORDER BY ic.key_ordinal), N'')
        FROM sys.key_constraints kc
        JOIN sys.indexes i ON kc.parent_object_id = i.object_id AND kc.unique_index_id = i.index_id
        JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id
        JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id
        WHERE kc.parent_object_id = OBJECT_ID(N'[sales].[SalesOrder]')
          AND kc.name = N'UQ_SalesOrder_OrderCustomer'
        GROUP BY kc.type, i.type_desc;

        IF ISNULL(@SoDef, N'') <> N'UQ|NONCLUSTERED|1:SalesOrderID:0,2:CustomerID:0'
        BEGIN
            DECLARE @SoErr NVARCHAR(500) =
                N'CONFLICT ABORT: Existing [UQ_SalesOrder_OrderCustomer] definition [' + ISNULL(@SoDef, N'UNKNOWN') +
                N'] does not match expected [UQ|NONCLUSTERED|1:SalesOrderID:0,2:CustomerID:0].';
            THROW 50046, @SoErr, 1;
        END;

        PRINT N'[UQ_SalesOrder_OrderCustomer] already exists with matching definition; skipping.';
    END;

    /* 2. [sales].[SalesOrderLine].[UQ_SalesOrderLine_OrderAndLine] (SalesOrderID ASC, SalesOrderLineID ASC) */
    IF NOT EXISTS (
        SELECT 1
        FROM sys.key_constraints kc
        WHERE kc.parent_object_id = OBJECT_ID(N'[sales].[SalesOrderLine]')
          AND kc.name = N'UQ_SalesOrderLine_OrderAndLine'
    )
    BEGIN
        ALTER TABLE [sales].[SalesOrderLine]
            ADD CONSTRAINT [UQ_SalesOrderLine_OrderAndLine]
                UNIQUE NONCLUSTERED ([SalesOrderID] ASC, [SalesOrderLineID] ASC);

        PRINT N'Added [UQ_SalesOrderLine_OrderAndLine] on [sales].[SalesOrderLine].';
    END
    ELSE
    BEGIN
        DECLARE @SolDef NVARCHAR(400);
        SELECT @SolDef =
            kc.type COLLATE DATABASE_DEFAULT + N'|' +
            i.type_desc COLLATE DATABASE_DEFAULT + N'|' +
            ISNULL(STRING_AGG(
                CAST(ic.key_ordinal AS NVARCHAR(5)) + N':' +
                c.name COLLATE DATABASE_DEFAULT + N':' +
                CAST(ic.is_descending_key AS NVARCHAR(1)),
                N','
            ) WITHIN GROUP (ORDER BY ic.key_ordinal), N'')
        FROM sys.key_constraints kc
        JOIN sys.indexes i ON kc.parent_object_id = i.object_id AND kc.unique_index_id = i.index_id
        JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id
        JOIN sys.columns c ON ic.object_id = c.object_id AND ic.column_id = c.column_id
        WHERE kc.parent_object_id = OBJECT_ID(N'[sales].[SalesOrderLine]')
          AND kc.name = N'UQ_SalesOrderLine_OrderAndLine'
        GROUP BY kc.type, i.type_desc;

        IF ISNULL(@SolDef, N'') <> N'UQ|NONCLUSTERED|1:SalesOrderID:0,2:SalesOrderLineID:0'
        BEGIN
            DECLARE @SolErr NVARCHAR(500) =
                N'CONFLICT ABORT: Existing [UQ_SalesOrderLine_OrderAndLine] definition [' + ISNULL(@SolDef, N'UNKNOWN') +
                N'] does not match expected [UQ|NONCLUSTERED|1:SalesOrderID:0,2:SalesOrderLineID:0].';
            THROW 50047, @SolErr, 1;
        END;

        PRINT N'[UQ_SalesOrderLine_OrderAndLine] already exists with matching definition; skipping.';
    END;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    THROW;
END CATCH;
GO
