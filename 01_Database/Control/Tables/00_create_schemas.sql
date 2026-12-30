/*
    Schema DDL : [ctl] (DE_FOOD_CONTROL)
    Purpose    : Creates the ETL orchestration, watermark, data-quality, and quarantine schema.
    Safety     : Non-destructive; creates schema only if absent.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF SCHEMA_ID(N'ctl') IS NULL
BEGIN
    EXEC (N'CREATE SCHEMA [ctl] AUTHORIZATION [dbo];');
END;
GO
