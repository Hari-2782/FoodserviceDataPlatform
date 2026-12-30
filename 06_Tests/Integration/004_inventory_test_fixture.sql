/*
    Inventory integration test fixture
    Target: DE_FOOD_SOURCE_DEV ONLY

    Creates:
      1 ProductCategory
      1 Supplier
      1 DistributionCentre
      2 Products
      1 PurchaseOrder
      2 PurchaseOrderLines
      1 PurchaseReceipt
      2 PurchaseReceiptLines

    All rows use TEST- identifiers and the script is re-runnable.
    It does not post inventory. Run the posting procedure only after
    reviewing the generated receipt and line quantities.
*/
USE DE_FOOD_SOURCE_DEV;
GO
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

IF DB_NAME() <> N'DE_FOOD_SOURCE_DEV'
    THROW 51100, 'Wrong database. This fixture is restricted to DE_FOOD_SOURCE_DEV.', 1;
GO

DECLARE
    @CategoryID INT,
    @SupplierID INT,
    @CentreID INT,
    @Product1ID INT,
    @Product2ID INT,
    @PurchaseOrderID BIGINT,
    @PurchaseOrderLine1ID BIGINT,
    @PurchaseOrderLine2ID BIGINT,
    @PurchaseReceiptID BIGINT,
    @PurchaseReceiptLine1ID BIGINT,
    @PurchaseReceiptLine2ID BIGINT,
    @Today DATE = CONVERT(DATE, SYSUTCDATETIME());

BEGIN TRY
    BEGIN TRANSACTION;

    /* 1. Product category */
    SELECT @CategoryID = ProductCategoryID
    FROM core.ProductCategory WITH (UPDLOCK, HOLDLOCK)
    WHERE CategoryCode = 'TEST-CAT-001';

    IF @CategoryID IS NULL
    BEGIN
        INSERT INTO core.ProductCategory
            (CategoryCode, CategoryName, ParentCategoryID, IsActive)
        VALUES
            ('TEST-CAT-001', 'Test Inventory Category', NULL, 1);

        SET @CategoryID = CONVERT(INT, SCOPE_IDENTITY());
    END;

    /* 2. Supplier */
    SELECT @SupplierID = SupplierID
    FROM core.Supplier WITH (UPDLOCK, HOLDLOCK)
    WHERE SupplierCode = 'TEST-SUP-001';

    IF @SupplierID IS NULL
    BEGIN
        INSERT INTO core.Supplier
            (SupplierCode, SupplierName, ContactEmail, Phone, Country, IsActive)
        VALUES
            ('TEST-SUP-001', 'Test Inventory Supplier',
             'inventory-test@example.invalid', '+94000000001', 'Sri Lanka', 1);

        SET @SupplierID = CONVERT(INT, SCOPE_IDENTITY());
    END;

    /* 3. Distribution centre */
    SELECT @CentreID = DistributionCentreID
    FROM core.DistributionCentre WITH (UPDLOCK, HOLDLOCK)
    WHERE CentreCode = 'TEST-DC-001';

    IF @CentreID IS NULL
    BEGIN
        INSERT INTO core.DistributionCentre
            (CentreCode, CentreName, City, Province, Country, IsActive)
        VALUES
            ('TEST-DC-001', 'Test Inventory Distribution Centre',
             'Colombo', 'Western', 'Sri Lanka', 1);

        SET @CentreID = CONVERT(INT, SCOPE_IDENTITY());
    END;

    /* 4. Products */
    SELECT @Product1ID = ProductID
    FROM core.Product WITH (UPDLOCK, HOLDLOCK)
    WHERE ProductCode = 'TEST-PROD-001';

    IF @Product1ID IS NULL
    BEGIN
        INSERT INTO core.Product
            (ProductCode, ProductName, ProductCategoryID, PrimarySupplierID,
             UnitOfMeasure, UnitCost, UnitPrice, IsPerishable, IsActive)
        VALUES
            ('TEST-PROD-001', 'Test Frozen Chicken', @CategoryID, @SupplierID,
             'KG', 20.00, 28.00, 1, 1);

        SET @Product1ID = CONVERT(INT, SCOPE_IDENTITY());
    END;

    SELECT @Product2ID = ProductID
    FROM core.Product WITH (UPDLOCK, HOLDLOCK)
    WHERE ProductCode = 'TEST-PROD-002';

    IF @Product2ID IS NULL
    BEGIN
        INSERT INTO core.Product
            (ProductCode, ProductName, ProductCategoryID, PrimarySupplierID,
             UnitOfMeasure, UnitCost, UnitPrice, IsPerishable, IsActive)
        VALUES
            ('TEST-PROD-002', 'Test Dry Rice', @CategoryID, @SupplierID,
             'KG', 40.00, 52.00, 0, 1);

        SET @Product2ID = CONVERT(INT, SCOPE_IDENTITY());
    END;

    /* 5. Purchase order header */
    SELECT @PurchaseOrderID = PurchaseOrderID
    FROM procurement.PurchaseOrder WITH (UPDLOCK, HOLDLOCK)
    WHERE SourceSystemCode = 'TEST'
      AND SourcePurchaseOrderID = 'TEST-PO-INV-001';

    IF @PurchaseOrderID IS NULL
    BEGIN
        INSERT INTO procurement.PurchaseOrder
        (
            SourceSystemCode, SourcePurchaseOrderID, PurchaseOrderNumber,
            SupplierID, DistributionCentreID, OrderDate, ExpectedDeliveryDate,
            OrderStatus, CurrencyCode, SubTotalAmount, DiscountTotalAmount,
            TaxTotalAmount, OrderTotalAmount, IsDeleted
        )
        VALUES
        (
            'TEST', 'TEST-PO-INV-001', 'TEST-PO-INV-001',
            @SupplierID, @CentreID, @Today, DATEADD(DAY, 7, @Today),
            'Approved', 'LKR', 400.0000, 0.0000,
            0.0000, 400.0000, 0
        );

        SET @PurchaseOrderID = CONVERT(BIGINT, SCOPE_IDENTITY());
    END;

    /* 6. Purchase order lines */
    SELECT @PurchaseOrderLine1ID = PurchaseOrderLineID
    FROM procurement.PurchaseOrderLine WITH (UPDLOCK, HOLDLOCK)
    WHERE SourceSystemCode = 'TEST'
      AND SourcePurchaseOrderLineID = 'TEST-PO-INV-001-L1';

    IF @PurchaseOrderLine1ID IS NULL
    BEGIN
        INSERT INTO procurement.PurchaseOrderLine
        (
            PurchaseOrderID, LineNumber, SourceSystemCode,
            SourcePurchaseOrderLineID, ProductID, OrderedQuantity,
            UnitCost, DiscountRate, DiscountAmount, IsDeleted
        )
        VALUES
        (
            @PurchaseOrderID, 1, 'TEST', 'TEST-PO-INV-001-L1',
            @Product1ID, 10.000, 20.0000, 0.0000, 0.0000, 0
        );

        SET @PurchaseOrderLine1ID = CONVERT(BIGINT, SCOPE_IDENTITY());
    END;

    SELECT @PurchaseOrderLine2ID = PurchaseOrderLineID
    FROM procurement.PurchaseOrderLine WITH (UPDLOCK, HOLDLOCK)
    WHERE SourceSystemCode = 'TEST'
      AND SourcePurchaseOrderLineID = 'TEST-PO-INV-001-L2';

    IF @PurchaseOrderLine2ID IS NULL
    BEGIN
        INSERT INTO procurement.PurchaseOrderLine
        (
            PurchaseOrderID, LineNumber, SourceSystemCode,
            SourcePurchaseOrderLineID, ProductID, OrderedQuantity,
            UnitCost, DiscountRate, DiscountAmount, IsDeleted
        )
        VALUES
        (
            @PurchaseOrderID, 2, 'TEST', 'TEST-PO-INV-001-L2',
            @Product2ID, 5.000, 40.0000, 0.0000, 0.0000, 0
        );

        SET @PurchaseOrderLine2ID = CONVERT(BIGINT, SCOPE_IDENTITY());
    END;

    /* 7. Receipt header */
    SELECT @PurchaseReceiptID = PurchaseReceiptID
    FROM procurement.PurchaseReceipt WITH (UPDLOCK, HOLDLOCK)
    WHERE SourceSystemCode = 'TEST'
      AND SourceReceiptID = 'TEST-PR-INV-001';

    IF @PurchaseReceiptID IS NULL
    BEGIN
        INSERT INTO procurement.PurchaseReceipt
        (
            SourceSystemCode, SourceReceiptID, ReceiptNumber,
            PurchaseOrderID, ReceiptDate, SupplierDeliveryNote,
            ReceiptStatus, IsDeleted
        )
        VALUES
        (
            'TEST', 'TEST-PR-INV-001', 'TEST-PR-INV-001',
            @PurchaseOrderID, @Today, 'TEST-DN-INV-001',
            'Received', 0
        );

        SET @PurchaseReceiptID = CONVERT(BIGINT, SCOPE_IDENTITY());
    END;

    /* 8. Receipt lines: received = accepted + rejected */
    SELECT @PurchaseReceiptLine1ID = PurchaseReceiptLineID
    FROM procurement.PurchaseReceiptLine WITH (UPDLOCK, HOLDLOCK)
    WHERE SourceSystemCode = 'TEST'
      AND SourceReceiptLineID = 'TEST-PR-INV-001-L1';

    IF @PurchaseReceiptLine1ID IS NULL
    BEGIN
        INSERT INTO procurement.PurchaseReceiptLine
        (
            PurchaseReceiptID, PurchaseOrderID, PurchaseOrderLineID,
            LineNumber, SourceSystemCode, SourceReceiptLineID,
            ReceivedQuantity, AcceptedQuantity, RejectedQuantity,
            RejectionReason, LotNumber, ExpiryDate, IsDeleted
        )
        VALUES
        (
            @PurchaseReceiptID, @PurchaseOrderID, @PurchaseOrderLine1ID,
            1, 'TEST', 'TEST-PR-INV-001-L1',
            9.000, 8.000, 1.000,
            'Packaging damage - test fixture', 'TEST-LOT-CHICKEN-001',
            DATEADD(DAY, 90, @Today), 0
        );

        SET @PurchaseReceiptLine1ID = CONVERT(BIGINT, SCOPE_IDENTITY());
    END;

    SELECT @PurchaseReceiptLine2ID = PurchaseReceiptLineID
    FROM procurement.PurchaseReceiptLine WITH (UPDLOCK, HOLDLOCK)
    WHERE SourceSystemCode = 'TEST'
      AND SourceReceiptLineID = 'TEST-PR-INV-001-L2';

    IF @PurchaseReceiptLine2ID IS NULL
    BEGIN
        INSERT INTO procurement.PurchaseReceiptLine
        (
            PurchaseReceiptID, PurchaseOrderID, PurchaseOrderLineID,
            LineNumber, SourceSystemCode, SourceReceiptLineID,
            ReceivedQuantity, AcceptedQuantity, RejectedQuantity,
            RejectionReason, LotNumber, ExpiryDate, IsDeleted
        )
        VALUES
        (
            @PurchaseReceiptID, @PurchaseOrderID, @PurchaseOrderLine2ID,
            2, 'TEST', 'TEST-PR-INV-001-L2',
            5.000, 4.000, 1.000,
            'Quantity variance - test fixture', 'TEST-LOT-RICE-001',
            NULL, 0
        );

        SET @PurchaseReceiptLine2ID = CONVERT(BIGINT, SCOPE_IDENTITY());
    END;

    COMMIT TRANSACTION;

    /* Output fixture identifiers and expected quantities. */
    SELECT
        @CategoryID AS TestCategoryID,
        @SupplierID AS TestSupplierID,
        @CentreID AS TestDistributionCentreID,
        @Product1ID AS TestProduct1ID,
        @Product2ID AS TestProduct2ID,
        @PurchaseOrderID AS TestPurchaseOrderID,
        @PurchaseReceiptID AS TestPurchaseReceiptID;

    SELECT
        pr.PurchaseReceiptID,
        pr.ReceiptNumber,
        pr.ReceiptStatus,
        rl.PurchaseReceiptLineID,
        rl.LineNumber,
        pol.ProductID,
        rl.ReceivedQuantity,
        rl.AcceptedQuantity,
        rl.RejectedQuantity,
        rl.LotNumber,
        rl.ExpiryDate
    FROM procurement.PurchaseReceipt AS pr
    INNER JOIN procurement.PurchaseReceiptLine AS rl
        ON rl.PurchaseReceiptID = pr.PurchaseReceiptID
    INNER JOIN procurement.PurchaseOrderLine AS pol
        ON pol.PurchaseOrderID = rl.PurchaseOrderID
       AND pol.PurchaseOrderLineID = rl.PurchaseOrderLineID
    WHERE pr.PurchaseReceiptID = @PurchaseReceiptID
    ORDER BY rl.LineNumber;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;
GO
