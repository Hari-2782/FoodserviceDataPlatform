/*
    003_inventory_PostPurchaseReceipt.sql

    Purpose:
      Post accepted purchase receipt quantities into inventory.
      All lot creation, balance changes, ledger inserts, and receipt status
      transition occur in one transaction.

    Target:
      DE_FOOD_SOURCE_DEV

    Prerequisites:
      inventory.InventoryLot
      inventory.InventoryBalance
      inventory.InventoryTransaction
      procurement.PurchaseReceipt
      procurement.PurchaseReceiptLine
      procurement.PurchaseOrder
      procurement.PurchaseOrderLine

    Execute in the target database after reviewing this script.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE inventory.usp_PostPurchaseReceipt
    @PurchaseReceiptID BIGINT,
    @PostedBy          NVARCHAR(128) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @PurchaseReceiptID IS NULL OR @PurchaseReceiptID <= 0
        THROW 51001, 'A valid PurchaseReceiptID is required.', 1;

    SET @PostedBy = COALESCE(NULLIF(LTRIM(RTRIM(@PostedBy)), N''), ORIGINAL_LOGIN());

    DECLARE
        @ReceiptStatus VARCHAR(20),
        @PurchaseOrderID BIGINT,
        @DistributionCentreID INT,
        @IsReceiptDeleted BIT,
        @IsOrderDeleted BIT,
        @MovementCount INT = 0,
        @NowUtc DATETIME2(3) = SYSUTCDATETIME();

    BEGIN TRY
        BEGIN TRANSACTION;

        /*
          Lock the receipt header until commit. Concurrent attempts for the
          same receipt serialize here.
        */
        SELECT
            @ReceiptStatus = pr.ReceiptStatus,
            @PurchaseOrderID = pr.PurchaseOrderID,
            @IsReceiptDeleted = pr.IsDeleted,
            @DistributionCentreID = po.DistributionCentreID,
            @IsOrderDeleted = po.IsDeleted
        FROM procurement.PurchaseReceipt AS pr WITH (UPDLOCK, HOLDLOCK)
        INNER JOIN procurement.PurchaseOrder AS po WITH (HOLDLOCK)
            ON po.PurchaseOrderID = pr.PurchaseOrderID
        WHERE pr.PurchaseReceiptID = @PurchaseReceiptID;

        IF @ReceiptStatus IS NULL
            THROW 51002, 'Purchase receipt was not found.', 1;

        IF @ReceiptStatus = 'Posted'
        BEGIN
            COMMIT TRANSACTION;

            SELECT
                @PurchaseReceiptID AS PurchaseReceiptID,
                CAST('AlreadyPosted' AS VARCHAR(20)) AS PostingResult,
                CAST(0 AS INT) AS LedgerRowsInserted;
            RETURN;
        END;

        IF @IsReceiptDeleted = 1 OR @IsOrderDeleted = 1
            THROW 51003, 'Deleted receipts or purchase orders cannot be posted.', 1;

        IF @ReceiptStatus NOT IN ('Received', 'Inspected')
            THROW 51004, 'Only Received or Inspected receipts can be posted.', 1;

        IF NOT EXISTS
        (
            SELECT 1
            FROM procurement.PurchaseReceiptLine AS rl
            WHERE rl.PurchaseReceiptID = @PurchaseReceiptID
              AND rl.PurchaseOrderID = @PurchaseOrderID
              AND rl.IsDeleted = 0
        )
            THROW 51005, 'The receipt has no active receipt lines.', 1;

        /*
          A receipt line must reference a product through its purchase-order
          line. The existing composite FK enforces order-line ownership.
        */
        IF EXISTS
        (
            SELECT 1
            FROM procurement.PurchaseReceiptLine AS rl
            LEFT JOIN procurement.PurchaseOrderLine AS pol
                ON pol.PurchaseOrderID = rl.PurchaseOrderID
               AND pol.PurchaseOrderLineID = rl.PurchaseOrderLineID
            WHERE rl.PurchaseReceiptID = @PurchaseReceiptID
              AND rl.IsDeleted = 0
              AND (pol.PurchaseOrderLineID IS NULL OR pol.IsDeleted = 1)
        )
            THROW 51006, 'A receipt line references a missing or deleted purchase-order line.', 1;

        DECLARE
            @PurchaseReceiptLineID BIGINT,
            @ProductID INT,
            @AcceptedQuantity DECIMAL(18,3),
            @LotNumber VARCHAR(50),
            @ExpiryDate DATE,
            @EffectiveLotNumber VARCHAR(80),
            @InventoryLotID BIGINT,
            @ExistingExpiryDate DATE,
            @PostingReference VARCHAR(120);

        DECLARE ReceiptLineCursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT
                rl.PurchaseReceiptLineID,
                pol.ProductID,
                rl.AcceptedQuantity,
                rl.LotNumber,
                rl.ExpiryDate
            FROM procurement.PurchaseReceiptLine AS rl
            INNER JOIN procurement.PurchaseOrderLine AS pol
                ON pol.PurchaseOrderID = rl.PurchaseOrderID
               AND pol.PurchaseOrderLineID = rl.PurchaseOrderLineID
            WHERE rl.PurchaseReceiptID = @PurchaseReceiptID
              AND rl.PurchaseOrderID = @PurchaseOrderID
              AND rl.IsDeleted = 0
              AND pol.IsDeleted = 0
              AND rl.AcceptedQuantity > 0
            ORDER BY rl.PurchaseReceiptLineID;

        OPEN ReceiptLineCursor;

        FETCH NEXT FROM ReceiptLineCursor
        INTO @PurchaseReceiptLineID, @ProductID, @AcceptedQuantity,
             @LotNumber, @ExpiryDate;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            /*
              Missing supplier lot numbers receive a stable internal lot
              identifier tied to this receipt line. This prevents unrelated
              unlabelled stock from being merged.
            */
            SET @EffectiveLotNumber =
                CASE
                    WHEN NULLIF(LTRIM(RTRIM(@LotNumber)), '') IS NOT NULL
                        THEN CONVERT(VARCHAR(80), LTRIM(RTRIM(@LotNumber)))
                    ELSE CONCAT('SYS-PR-', @PurchaseReceiptID, '-', @PurchaseReceiptLineID)
                END;

            SET @InventoryLotID = NULL;
            SET @ExistingExpiryDate = NULL;

            SELECT
                @InventoryLotID = il.InventoryLotID,
                @ExistingExpiryDate = il.ExpiryDate
            FROM inventory.InventoryLot AS il WITH (UPDLOCK, HOLDLOCK)
            WHERE il.ProductID = @ProductID
              AND il.DistributionCentreID = @DistributionCentreID
              AND il.LotNumber = @EffectiveLotNumber;

            IF @InventoryLotID IS NULL
            BEGIN
                INSERT INTO inventory.InventoryLot
                (
                    ProductID,
                    DistributionCentreID,
                    LotNumber,
                    ExpiryDate,
                    IsSystemGenerated
                )
                VALUES
                (
                    @ProductID,
                    @DistributionCentreID,
                    @EffectiveLotNumber,
                    @ExpiryDate,
                    CASE WHEN @LotNumber IS NULL OR LTRIM(RTRIM(@LotNumber)) = ''
                         THEN 1 ELSE 0 END
                );

                SET @InventoryLotID = CONVERT(BIGINT, SCOPE_IDENTITY());
            END
            ELSE IF
            (
                @ExistingExpiryDate <> @ExpiryDate
                OR (@ExistingExpiryDate IS NULL AND @ExpiryDate IS NOT NULL)
                OR (@ExistingExpiryDate IS NOT NULL AND @ExpiryDate IS NULL)
            )
            BEGIN
                CLOSE ReceiptLineCursor;
                DEALLOCATE ReceiptLineCursor;
                THROW 51007, 'The existing product/centre/lot has a different expiry date. Resolve the lot discrepancy before posting.', 1;
            END;

            /*
              Create the projection row if this is the first movement for
              the lot. The lot key is protected by UPDLOCK/HOLDLOCK above.
            */
            IF NOT EXISTS
            (
                SELECT 1
                FROM inventory.InventoryBalance WITH (UPDLOCK, HOLDLOCK)
                WHERE InventoryLotID = @InventoryLotID
            )
            BEGIN
                INSERT INTO inventory.InventoryBalance
                    (InventoryLotID, OnHandQuantity, ReservedQuantity,
                     LastMovementAtUtc)
                VALUES
                    (@InventoryLotID, 0, 0, NULL);
            END;

            SET @PostingReference =
                CONCAT('PR:', @PurchaseReceiptID, ':', @PurchaseReceiptLineID);

            /*
              Insert ledger movement and update the balance in the same
              transaction. Unique PostingReference prevents duplicate lines.
            */
            INSERT INTO inventory.InventoryTransaction
            (
                InventoryLotID,
                MovementType,
                QuantityChange,
                SourceDocumentType,
                SourceDocumentID,
                SourceDocumentLineID,
                PostingReference,
                OccurredAtUtc,
                CreatedBy,
                Notes
            )
            VALUES
            (
                @InventoryLotID,
                'Receipt',
                @AcceptedQuantity,
                'PurchaseReceipt',
                @PurchaseReceiptID,
                @PurchaseReceiptLineID,
                @PostingReference,
                CONVERT(DATETIME2(3), @NowUtc),
                @PostedBy,
                N'Accepted purchase receipt quantity posted to inventory.'
            );

            UPDATE inventory.InventoryBalance
            SET
                OnHandQuantity = OnHandQuantity + @AcceptedQuantity,
                LastMovementAtUtc = @NowUtc,
                ModifiedAtUtc = @NowUtc
            WHERE InventoryLotID = @InventoryLotID;

            SET @MovementCount += 1;

            FETCH NEXT FROM ReceiptLineCursor
            INTO @PurchaseReceiptLineID, @ProductID, @AcceptedQuantity,
                 @LotNumber, @ExpiryDate;
        END;

        CLOSE ReceiptLineCursor;
        DEALLOCATE ReceiptLineCursor;

        UPDATE procurement.PurchaseReceipt
        SET
            ReceiptStatus = 'Posted',
            ModifiedAtUtc = @NowUtc
        WHERE PurchaseReceiptID = @PurchaseReceiptID
          AND ReceiptStatus IN ('Received', 'Inspected');

        IF @@ROWCOUNT <> 1
            THROW 51008, 'Receipt status changed during posting. No inventory changes were committed.', 1;

        COMMIT TRANSACTION;

        SELECT
            @PurchaseReceiptID AS PurchaseReceiptID,
            CAST('Posted' AS VARCHAR(20)) AS PostingResult,
            @MovementCount AS LedgerRowsInserted;
    END TRY
    BEGIN CATCH
        IF CURSOR_STATUS('local', 'ReceiptLineCursor') >= 0
            CLOSE ReceiptLineCursor;

        IF CURSOR_STATUS('local', 'ReceiptLineCursor') >= -1
            DEALLOCATE ReceiptLineCursor;

        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO
