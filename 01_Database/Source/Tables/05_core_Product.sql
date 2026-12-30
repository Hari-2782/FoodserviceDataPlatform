/*
    Baseline Table DDL: [core].[Product]
    Deploy Order : 5 of 5 (depends on [core].[ProductCategory], [core].[Supplier])
    Safety       : Non-destructive. Creates table only if it does not already exist.
    Note         : Preserves exact live SQL Server constraint names for 1:1 reproducibility.
                   Future tables should use explicit named constraints.
*/

IF OBJECT_ID(N'[core].[Product]', N'U') IS NULL
BEGIN
    CREATE TABLE [core].[Product]
    (
        [ProductID]         INT IDENTITY(1,1) NOT NULL,
        [ProductCode]       VARCHAR(30)       NOT NULL,
        [ProductName]       VARCHAR(200)      NOT NULL,
        [ProductCategoryID] INT               NOT NULL,
        [PrimarySupplierID] INT               NOT NULL,
        [UnitOfMeasure]     VARCHAR(20)       NOT NULL,
        [UnitCost]          DECIMAL(18,2)     NOT NULL,
        [UnitPrice]         DECIMAL(18,2)     NOT NULL,
        [IsPerishable]      BIT               NOT NULL
            CONSTRAINT [DF__Product__IsPeris__619B8048] DEFAULT ((0)),
        [IsActive]          BIT               NOT NULL
            CONSTRAINT [DF__Product__IsActiv__628FA481] DEFAULT ((1)),
        [CreatedAt]         DATETIME2(0)      NOT NULL
            CONSTRAINT [DF__Product__Created__6383C8BA] DEFAULT (sysutcdatetime()),

        CONSTRAINT [PK__Product__B40CC6EDCF15E8FE]
            PRIMARY KEY CLUSTERED ([ProductID] ASC),

        CONSTRAINT [UQ__Product__2F4E024FCF25CDD4]
            UNIQUE NONCLUSTERED ([ProductCode] ASC),

        CONSTRAINT [FK_Product_Category]
            FOREIGN KEY ([ProductCategoryID])
            REFERENCES [core].[ProductCategory] ([ProductCategoryID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [FK_Product_Supplier]
            FOREIGN KEY ([PrimarySupplierID])
            REFERENCES [core].[Supplier] ([SupplierID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_Product_Cost]
            CHECK ([UnitCost]>=(0)),

        CONSTRAINT [CK_Product_Price]
            CHECK ([UnitPrice]>=(0))
    );
END;
GO
