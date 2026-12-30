/*
    Seed Script : 07_seed_dimension_sentinels.sql (DE_FOOD_DW)
    Purpose     : Idempotently seeds -1 (Unknown) and -2 (Not Applicable) sentinel members
                  across all five IDENTITY dimensions using IDENTITY_INSERT ON/OFF.
                  Positive identity keys remain starting at 1.
    Safety      : Non-destructive and repeatable (IF NOT EXISTS per sentinel key).
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* 1. dw.DimDistributionCentre */
IF NOT EXISTS (SELECT 1 FROM [dw].[DimDistributionCentre] WHERE [DistributionCentreKey] = -1)
   OR NOT EXISTS (SELECT 1 FROM [dw].[DimDistributionCentre] WHERE [DistributionCentreKey] = -2)
BEGIN
    SET IDENTITY_INSERT [dw].[DimDistributionCentre] ON;
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimDistributionCentre] WHERE [DistributionCentreKey] = -1)
        INSERT INTO [dw].[DimDistributionCentre] ([DistributionCentreKey], [CentreCode], [CentreName], [City], [Province], [Country], [IsActive], [RowHash], [IsInferred], [LastSeenBatchID])
        VALUES (-1, 'UNK', 'Unknown Distribution Centre', 'Unknown', 'Unknown', 'Unknown', 0, 0x00, 0, 0);
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimDistributionCentre] WHERE [DistributionCentreKey] = -2)
        INSERT INTO [dw].[DimDistributionCentre] ([DistributionCentreKey], [CentreCode], [CentreName], [City], [Province], [Country], [IsActive], [RowHash], [IsInferred], [LastSeenBatchID])
        VALUES (-2, 'N/A', 'Not Applicable', 'N/A', 'N/A', 'N/A', 0, 0x00, 0, 0);
    SET IDENTITY_INSERT [dw].[DimDistributionCentre] OFF;
END;
GO

/* 2. dw.DimSupplier */
IF NOT EXISTS (SELECT 1 FROM [dw].[DimSupplier] WHERE [SupplierKey] = -1)
   OR NOT EXISTS (SELECT 1 FROM [dw].[DimSupplier] WHERE [SupplierKey] = -2)
BEGIN
    SET IDENTITY_INSERT [dw].[DimSupplier] ON;
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimSupplier] WHERE [SupplierKey] = -1)
        INSERT INTO [dw].[DimSupplier] ([SupplierKey], [SupplierCode], [SupplierName], [ContactEmail], [Phone], [Country], [IsActive], [RowHash], [IsInferred], [LastSeenBatchID])
        VALUES (-1, 'UNK', 'Unknown Supplier', NULL, NULL, 'Unknown', 0, 0x00, 0, 0);
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimSupplier] WHERE [SupplierKey] = -2)
        INSERT INTO [dw].[DimSupplier] ([SupplierKey], [SupplierCode], [SupplierName], [ContactEmail], [Phone], [Country], [IsActive], [RowHash], [IsInferred], [LastSeenBatchID])
        VALUES (-2, 'N/A', 'Not Applicable', NULL, NULL, 'N/A', 0, 0x00, 0, 0);
    SET IDENTITY_INSERT [dw].[DimSupplier] OFF;
END;
GO

/* 3. dw.DimProduct */
IF NOT EXISTS (SELECT 1 FROM [dw].[DimProduct] WHERE [ProductKey] = -1)
   OR NOT EXISTS (SELECT 1 FROM [dw].[DimProduct] WHERE [ProductKey] = -2)
BEGIN
    SET IDENTITY_INSERT [dw].[DimProduct] ON;
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimProduct] WHERE [ProductKey] = -1)
        INSERT INTO [dw].[DimProduct] ([ProductKey], [ProductCode], [ProductName], [CategoryCode], [CategoryName], [ParentCategoryCode], [ParentCategoryName], [PrimarySupplierCode], [PrimarySupplierName], [UnitOfMeasure], [UnitCost], [UnitPrice], [IsPerishable], [IsActive], [RowHash], [EffectiveFromUtc], [EffectiveToUtc], [IsCurrent], [IsInferred], [LastSeenBatchID])
        VALUES (-1, 'UNK', 'Unknown Product', 'UNK', 'Unknown', 'UNK', 'Unknown', 'UNK', 'Unknown', 'UNK', 0.0000, 0.0000, 0, 0, 0x00, '1900-01-01T00:00:00.000', '9999-12-31T23:59:59.999', 1, 0, 0);
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimProduct] WHERE [ProductKey] = -2)
        INSERT INTO [dw].[DimProduct] ([ProductKey], [ProductCode], [ProductName], [CategoryCode], [CategoryName], [ParentCategoryCode], [ParentCategoryName], [PrimarySupplierCode], [PrimarySupplierName], [UnitOfMeasure], [UnitCost], [UnitPrice], [IsPerishable], [IsActive], [RowHash], [EffectiveFromUtc], [EffectiveToUtc], [IsCurrent], [IsInferred], [LastSeenBatchID])
        VALUES (-2, 'N/A', 'Not Applicable', 'N/A', 'N/A', 'N/A', 'N/A', 'N/A', 'N/A', 'N/A', 0.0000, 0.0000, 0, 0, 0x00, '1900-01-01T00:00:00.000', '9999-12-31T23:59:59.999', 1, 0, 0);
    SET IDENTITY_INSERT [dw].[DimProduct] OFF;
END;
GO

/* 4. dw.DimCustomer */
IF NOT EXISTS (SELECT 1 FROM [dw].[DimCustomer] WHERE [CustomerKey] = -1)
   OR NOT EXISTS (SELECT 1 FROM [dw].[DimCustomer] WHERE [CustomerKey] = -2)
BEGIN
    SET IDENTITY_INSERT [dw].[DimCustomer] ON;
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimCustomer] WHERE [CustomerKey] = -1)
        INSERT INTO [dw].[DimCustomer] ([CustomerKey], [CustomerCode], [CustomerName], [Email], [Phone], [CustomerType], [City], [Province], [HomeCentreCode], [HomeCentreName], [IsActive], [RowHashScd1], [RowHashScd2], [EffectiveFromUtc], [EffectiveToUtc], [IsCurrent], [IsInferred], [LastSeenBatchID])
        VALUES (-1, 'UNK', 'Unknown Customer', NULL, NULL, 'Unknown', 'Unknown', 'Unknown', 'UNK', 'Unknown', 0, 0x00, 0x00, '1900-01-01T00:00:00.000', '9999-12-31T23:59:59.999', 1, 0, 0);
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimCustomer] WHERE [CustomerKey] = -2)
        INSERT INTO [dw].[DimCustomer] ([CustomerKey], [CustomerCode], [CustomerName], [Email], [Phone], [CustomerType], [City], [Province], [HomeCentreCode], [HomeCentreName], [IsActive], [RowHashScd1], [RowHashScd2], [EffectiveFromUtc], [EffectiveToUtc], [IsCurrent], [IsInferred], [LastSeenBatchID])
        VALUES (-2, 'N/A', 'Not Applicable', NULL, NULL, 'N/A', 'N/A', 'N/A', 'N/A', 'N/A', 0, 0x00, 0x00, '1900-01-01T00:00:00.000', '9999-12-31T23:59:59.999', 1, 0, 0);
    SET IDENTITY_INSERT [dw].[DimCustomer] OFF;
END;
GO

/* 5. dw.DimCarrier */
IF NOT EXISTS (SELECT 1 FROM [dw].[DimCarrier] WHERE [CarrierKey] = -1)
   OR NOT EXISTS (SELECT 1 FROM [dw].[DimCarrier] WHERE [CarrierKey] = -2)
BEGIN
    SET IDENTITY_INSERT [dw].[DimCarrier] ON;
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimCarrier] WHERE [CarrierKey] = -1)
        INSERT INTO [dw].[DimCarrier] ([CarrierKey], [CarrierCode], [CarrierName], [CarrierType], [IsActive], [RowHash], [IsInferred], [LastSeenBatchID])
        VALUES (-1, 'UNK', 'Unknown Carrier', 'Unknown', 0, 0x00, 0, 0);
    IF NOT EXISTS (SELECT 1 FROM [dw].[DimCarrier] WHERE [CarrierKey] = -2)
        INSERT INTO [dw].[DimCarrier] ([CarrierKey], [CarrierCode], [CarrierName], [CarrierType], [IsActive], [RowHash], [IsInferred], [LastSeenBatchID])
        VALUES (-2, 'N/A', 'Customer Pickup / Unassigned', 'NotApplicable', 0, 0x00, 0, 0);
    SET IDENTITY_INSERT [dw].[DimCarrier] OFF;
END;
GO
