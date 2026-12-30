/*
    Baseline Table DDL: [core].[DistributionCentre]
    Deploy Order : 1 of 5 (no outgoing foreign keys; referenced by [core].[Customer])
    Safety       : Non-destructive. Creates table only if it does not already exist.
    Note         : Preserves exact live SQL Server constraint names for 1:1 reproducibility.
                   Future tables should use explicit named constraints.
*/

IF OBJECT_ID(N'[core].[DistributionCentre]', N'U') IS NULL
BEGIN
    CREATE TABLE [core].[DistributionCentre]
    (
        [DistributionCentreID] INT IDENTITY(1,1) NOT NULL,
        [CentreCode]           VARCHAR(20)       NOT NULL,
        [CentreName]           VARCHAR(150)      NOT NULL,
        [City]                 VARCHAR(100)      NOT NULL,
        [Province]             VARCHAR(100)      NOT NULL,
        [Country]              VARCHAR(100)      NOT NULL
            CONSTRAINT [DF__Distribut__Count__4BAC3F29] DEFAULT ('Sri Lanka'),
        [IsActive]             BIT               NOT NULL
            CONSTRAINT [DF__Distribut__IsAct__4CA06362] DEFAULT ((1)),
        [CreatedAt]            DATETIME2(0)      NOT NULL
            CONSTRAINT [DF__Distribut__Creat__4D94879B] DEFAULT (sysutcdatetime()),

        CONSTRAINT [PK__Distribu__769BD2A5514A286A]
            PRIMARY KEY CLUSTERED ([DistributionCentreID] ASC),

        CONSTRAINT [UQ__Distribu__9AD6D7595AE18A51]
            UNIQUE NONCLUSTERED ([CentreCode] ASC)
    );
END;
GO
