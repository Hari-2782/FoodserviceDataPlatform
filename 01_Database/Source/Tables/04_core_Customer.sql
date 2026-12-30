/*
    Baseline Table DDL: [core].[Customer]
    Deploy Order : 4 of 5 (depends on [core].[DistributionCentre])
    Safety       : Non-destructive. Creates table only if it does not already exist.
    Note         : Preserves exact live SQL Server constraint names for 1:1 reproducibility.
                   Future tables should use explicit named constraints.
*/

IF OBJECT_ID(N'[core].[Customer]', N'U') IS NULL
BEGIN
    CREATE TABLE [core].[Customer]
    (
        [CustomerID]           BIGINT IDENTITY(1,1) NOT NULL,
        [CustomerCode]         VARCHAR(30)          NOT NULL,
        [CustomerName]         VARCHAR(200)         NOT NULL,
        [CustomerType]         VARCHAR(30)          NOT NULL,
        [Email]                VARCHAR(255)         NULL,
        [Phone]                VARCHAR(30)          NULL,
        [City]                 VARCHAR(100)         NULL,
        [Province]             VARCHAR(100)         NULL,
        [DistributionCentreID] INT                  NOT NULL,
        [IsActive]             BIT                  NOT NULL
            CONSTRAINT [DF__Customer__IsActi__5165187F] DEFAULT ((1)),
        [CreatedAt]            DATETIME2(0)         NOT NULL
            CONSTRAINT [DF__Customer__Create__52593CB8] DEFAULT (sysutcdatetime()),

        CONSTRAINT [PK__Customer__A4AE64B841C6B836]
            PRIMARY KEY CLUSTERED ([CustomerID] ASC),

        CONSTRAINT [UQ__Customer__06678521D2898886]
            UNIQUE NONCLUSTERED ([CustomerCode] ASC),

        CONSTRAINT [FK_Customer_DistributionCentre]
            FOREIGN KEY ([DistributionCentreID])
            REFERENCES [core].[DistributionCentre] ([DistributionCentreID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_Customer_Type]
            CHECK ([CustomerType]='Institution' OR [CustomerType]='Retail' OR [CustomerType]='Hotel' OR [CustomerType]='Restaurant')
    );
END;
GO
