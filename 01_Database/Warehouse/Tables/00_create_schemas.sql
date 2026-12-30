/*
    Schema DDL : [stg], [dw], [mart] (DE_FOOD_DW)
    Purpose    : Creates the staging, dimensional warehouse, and BI semantic-view schemas.
    Safety     : Non-destructive; creates each schema only if absent.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF SCHEMA_ID(N'stg') IS NULL
    EXEC (N'CREATE SCHEMA [stg] AUTHORIZATION [dbo];');
GO

IF SCHEMA_ID(N'dw') IS NULL
    EXEC (N'CREATE SCHEMA [dw] AUTHORIZATION [dbo];');
GO

IF SCHEMA_ID(N'mart') IS NULL
    EXEC (N'CREATE SCHEMA [mart] AUTHORIZATION [dbo];');
GO
