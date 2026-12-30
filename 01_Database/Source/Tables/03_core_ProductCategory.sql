/*
    Baseline Table DDL: [core].[ProductCategory]
    Deploy Order : 3 of 5 (self-referencing FK; referenced by [core].[Product])
    Safety       : Non-destructive. Creates table only if it does not already exist.
    Note         : Preserves exact live SQL Server constraint names for 1:1 reproducibility.
                   Future tables should use explicit named constraints.
*/

IF OBJECT_ID(N'[core].[ProductCategory]', N'U') IS NULL
BEGIN
    CREATE TABLE [core].[ProductCategory]
    (
        [ProductCategoryID] INT IDENTITY(1,1) NOT NULL,
        [CategoryCode]      VARCHAR(30)       NOT NULL,
        [CategoryName]      VARCHAR(100)      NOT NULL,
        [ParentCategoryID]  INT               NULL,
        [IsActive]          BIT               NOT NULL
            CONSTRAINT [DF__ProductCa__IsAct__5CD6CB2B] DEFAULT ((1)),

        CONSTRAINT [PK__ProductC__3224ECEE320EAAAA]
            PRIMARY KEY CLUSTERED ([ProductCategoryID] ASC),

        CONSTRAINT [UQ__ProductC__371BA95519DDF99C]
            UNIQUE NONCLUSTERED ([CategoryCode] ASC),

        CONSTRAINT [FK_ProductCategory_Parent]
            FOREIGN KEY ([ParentCategoryID])
            REFERENCES [core].[ProductCategory] ([ProductCategoryID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION
    );
END;
GO
