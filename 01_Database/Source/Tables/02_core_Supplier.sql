/*
    Baseline Table DDL: [core].[Supplier]
    Deploy Order : 2 of 5 (no outgoing foreign keys; referenced by [core].[Product])
    Safety       : Non-destructive. Creates table only if it does not already exist.
    Note         : Preserves exact live SQL Server constraint names for 1:1 reproducibility.
                   Future tables should use explicit named constraints.
*/

IF OBJECT_ID(N'[core].[Supplier]', N'U') IS NULL
BEGIN
    CREATE TABLE [core].[Supplier]
    (
        [SupplierID]   INT IDENTITY(1,1) NOT NULL,
        [SupplierCode] VARCHAR(30)       NOT NULL,
        [SupplierName] VARCHAR(200)      NOT NULL,
        [ContactEmail] VARCHAR(255)      NULL,
        [Phone]        VARCHAR(30)       NULL,
        [Country]      VARCHAR(100)      NULL,
        [IsActive]     BIT               NOT NULL
            CONSTRAINT [DF__Supplier__IsActi__5812160E] DEFAULT ((1)),
        [CreatedAt]    DATETIME2(0)      NOT NULL
            CONSTRAINT [DF__Supplier__Create__59063A47] DEFAULT (sysutcdatetime()),

        CONSTRAINT [PK__Supplier__4BE6669453C37BB9]
            PRIMARY KEY CLUSTERED ([SupplierID] ASC),

        CONSTRAINT [UQ__Supplier__44BE981B160E41FB]
            UNIQUE NONCLUSTERED ([SupplierCode] ASC)
    );
END;
GO
