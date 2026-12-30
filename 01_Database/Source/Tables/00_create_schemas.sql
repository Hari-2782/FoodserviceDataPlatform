/*
    Baseline Schema Deployment: DE_FOOD_SOURCE
    Purpose : Idempotently create the 6 operational source schemas.
    Safety  : Read-safe / non-destructive. Does NOT drop or alter existing schemas.
    Source  : Verified live metadata from localhost\DEPROJECT.DE_FOOD_SOURCE.
*/

IF SCHEMA_ID(N'core') IS NULL
    EXEC (N'CREATE SCHEMA [core] AUTHORIZATION [dbo];');
GO

IF SCHEMA_ID(N'inventory') IS NULL
    EXEC (N'CREATE SCHEMA [inventory] AUTHORIZATION [dbo];');
GO

IF SCHEMA_ID(N'logistics') IS NULL
    EXEC (N'CREATE SCHEMA [logistics] AUTHORIZATION [dbo];');
GO

IF SCHEMA_ID(N'procurement') IS NULL
    EXEC (N'CREATE SCHEMA [procurement] AUTHORIZATION [dbo];');
GO

IF SCHEMA_ID(N'sales') IS NULL
    EXEC (N'CREATE SCHEMA [sales] AUTHORIZATION [dbo];');
GO

IF SCHEMA_ID(N'staging') IS NULL
    EXEC (N'CREATE SCHEMA [staging] AUTHORIZATION [dbo];');
GO
