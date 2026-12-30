/*
    Procedure    : [logistics].[usp_DispatchDelivery]
    Purpose      : Atomically dispatch a Planned or Picking delivery, deducting OnHandQuantity
                   from inventory.InventoryBalance, writing signed SalesFulfilment rows to
                   inventory.InventoryTransaction, transitioning DeliveryStatus to Dispatched,
                   and appending an immutable logistics.DeliveryEvent row.

    Lock Order   : Delivery -> SalesOrder -> SalesOrderLine (ASC) -> InventoryLot (ASC)
                   -> InventoryBalance (ASC) -> InventoryTransaction.
                   Matches inventory.usp_PostPurchaseReceipt ordering to avoid deadlocks.

    Idempotency  : On already-dispatched statuses, verifies exact ledger parity (row count,
                   no orphan rows, exact PostingReference/Lot/SalesOrderLine/QuantityChange)
                   before returning AlreadyDispatched. Throws 52010 on any inconsistency.

    Error Codes  : 52001 - 52029
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [logistics].[usp_DispatchDelivery]
    @DeliveryID                  BIGINT,
    @DispatchedBy                NVARCHAR(128) = NULL,
    @RequireCarrierForNonPickup  BIT = 1,
    @AllowExpiredLot             BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @DeliveryID IS NULL OR @DeliveryID <= 0
        THROW 52001, 'A valid positive DeliveryID is required.', 1;

    SET @DispatchedBy = COALESCE(NULLIF(LTRIM(RTRIM(@DispatchedBy)), N''), ORIGINAL_LOGIN());

    DECLARE
        @DeliveryStatus       VARCHAR(25),
        @SalesOrderID         BIGINT,
        @DistributionCentreID INT,
        @CarrierID            INT,
        @VehicleID            INT,
        @IsDeliveryDeleted    BIT,
        @DispatchedAtUtc      DATETIME2(3),
        @OrderStatus          VARCHAR(20),
        @IsOrderDeleted       BIT,
        @NowUtc               DATETIME2(3) = SYSUTCDATETIME(),
        @Prefix               VARCHAR(40)  = CONCAT('DLV:', @DeliveryID, ':%'),
        @ExpectedLedgerRows   INT = 0,
        @ActualLedgerRows     INT = 0,
        @MatchingLedgerRows   INT = 0,
        @LedgerRowsInserted   INT = 0;

    BEGIN TRY
        BEGIN TRANSACTION;

        /* 1. Lock Delivery header and SalesOrder */
        SELECT
            @DeliveryStatus       = d.[DeliveryStatus],
            @SalesOrderID         = d.[SalesOrderID],
            @DistributionCentreID = d.[DistributionCentreID],
            @CarrierID            = d.[CarrierID],
            @VehicleID            = d.[VehicleID],
            @IsDeliveryDeleted    = d.[IsDeleted],
            @DispatchedAtUtc      = d.[DispatchedAtUtc],
            @OrderStatus          = so.[OrderStatus],
            @IsOrderDeleted       = so.[IsDeleted]
        FROM [logistics].[Delivery] AS d WITH (UPDLOCK, HOLDLOCK)
        INNER JOIN [sales].[SalesOrder] AS so WITH (HOLDLOCK)
            ON so.[SalesOrderID] = d.[SalesOrderID]
        WHERE d.[DeliveryID] = @DeliveryID;

        IF @DeliveryStatus IS NULL
            THROW 52002, 'Delivery was not found.', 1;

        IF @IsDeliveryDeleted = 1 OR @IsOrderDeleted = 1
            THROW 52003, 'Deleted deliveries or sales orders cannot be dispatched.', 1;

        IF @DeliveryStatus = 'Cancelled' OR @OrderStatus = 'Cancelled'
            THROW 52004, 'Cancelled deliveries or sales orders cannot be dispatched.', 1;

        /* 2. Hardened idempotency check (never trust DeliveryStatus alone) */
        IF @DeliveryStatus IN ('Dispatched', 'InTransit', 'Delivered', 'PartiallyDelivered', 'Failed', 'Returned')
        BEGIN
            SELECT @ExpectedLedgerRows = COUNT(*)
            FROM [logistics].[DeliveryLine] AS dl
            WHERE dl.[DeliveryID] = @DeliveryID
              AND dl.[IsDeleted]  = 0
              AND dl.[DispatchedQuantity] > 0;

            SELECT @ActualLedgerRows = COUNT(*)
            FROM [inventory].[InventoryTransaction] AS it
            WHERE it.[PostingReference] LIKE @Prefix;

            SELECT @MatchingLedgerRows = COUNT(*)
            FROM [logistics].[DeliveryLine] AS dl
            INNER JOIN [inventory].[InventoryTransaction] AS it
                ON it.[PostingReference]     = CONCAT('DLV:', dl.[DeliveryID], ':', dl.[DeliveryLineID])
               AND it.[MovementType]         = 'SalesFulfilment'
               AND it.[SourceDocumentType]   = 'SalesOrder'
               AND it.[SourceDocumentID]     = dl.[SalesOrderID]
               AND it.[SourceDocumentLineID] = dl.[SalesOrderLineID]
               AND it.[InventoryLotID]       = dl.[InventoryLotID]
               AND it.[QuantityChange]       = -dl.[DispatchedQuantity]
            WHERE dl.[DeliveryID] = @DeliveryID
              AND dl.[IsDeleted]  = 0
              AND dl.[DispatchedQuantity] > 0;

            IF @ExpectedLedgerRows = 0
               OR @ActualLedgerRows <> @ExpectedLedgerRows
               OR @MatchingLedgerRows <> @ExpectedLedgerRows
            BEGIN
                THROW 52010, 'INCONSISTENT DISPATCH STATE: Delivery is marked dispatched, but inventory ledger entries do not match active delivery lines.', 1;
            END;

            COMMIT TRANSACTION;

            SELECT
                @DeliveryID AS [DeliveryID],
                CAST('AlreadyDispatched' AS VARCHAR(25)) AS [DispatchResult],
                CAST(0 AS INT) AS [LedgerRowsInserted],
                @DispatchedAtUtc AS [DispatchedAtUtc];
            RETURN;
        END;

        IF @DeliveryStatus NOT IN ('Planned', 'Picking')
            THROW 52005, 'Only Planned or Picking deliveries can be dispatched.', 1;

        /* Guard against orphan ledger entries on undispatched delivery */
        IF EXISTS (SELECT 1 FROM [inventory].[InventoryTransaction] WITH (HOLDLOCK) WHERE [PostingReference] LIKE @Prefix)
            THROW 52011, 'ORPHAN LEDGER DETECTED: Dispatch inventory transactions already exist for this undispatched delivery.', 1;

        IF @RequireCarrierForNonPickup = 1 AND @CarrierID IS NULL
            THROW 52006, 'CarrierID is required before dispatching when @RequireCarrierForNonPickup = 1.', 1;

        /* 3. Stage active delivery lines */
        DECLARE @Lines TABLE
        (
            [DeliveryLineID]     BIGINT        NOT NULL PRIMARY KEY,
            [SalesOrderID]       BIGINT        NOT NULL,
            [SalesOrderLineID]   BIGINT        NOT NULL,
            [InventoryLotID]     BIGINT        NULL,
            [DispatchedQuantity] DECIMAL(18,3) NOT NULL
        );

        INSERT INTO @Lines ([DeliveryLineID], [SalesOrderID], [SalesOrderLineID], [InventoryLotID], [DispatchedQuantity])
        SELECT
            dl.[DeliveryLineID],
            dl.[SalesOrderID],
            dl.[SalesOrderLineID],
            dl.[InventoryLotID],
            dl.[DispatchedQuantity]
        FROM [logistics].[DeliveryLine] AS dl WITH (HOLDLOCK)
        WHERE dl.[DeliveryID]   = @DeliveryID
          AND dl.[SalesOrderID] = @SalesOrderID
          AND dl.[IsDeleted]    = 0;

        IF NOT EXISTS (SELECT 1 FROM @Lines)
            THROW 52007, 'Delivery has no active delivery lines.', 1;

        IF EXISTS (SELECT 1 FROM @Lines WHERE [InventoryLotID] IS NULL OR [DispatchedQuantity] <= 0)
            THROW 52008, 'Every active delivery line must have a non-null InventoryLotID and DispatchedQuantity > 0 before dispatch.', 1;

        /* 4. Pre-aggregate by SalesOrderLineID & lock in ascending key order */
        DECLARE @OrderLineTotals TABLE
        (
            [SalesOrderLineID] BIGINT        NOT NULL PRIMARY KEY,
            [ThisDispatchQty]  DECIMAL(18,3) NOT NULL
        );

        INSERT INTO @OrderLineTotals ([SalesOrderLineID], [ThisDispatchQty])
        SELECT [SalesOrderLineID], SUM([DispatchedQuantity])
        FROM @Lines
        GROUP BY [SalesOrderLineID];

        -- Acquire deterministic ascending locks on SalesOrderLine rows
        DECLARE @LockSol TABLE
        (
            [SalesOrderLineID] BIGINT        NOT NULL PRIMARY KEY,
            [ProductID]        INT           NOT NULL,
            [OrderedQuantity]  DECIMAL(18,3) NOT NULL,
            [IsDeleted]        BIT           NOT NULL
        );

        INSERT INTO @LockSol ([SalesOrderLineID], [ProductID], [OrderedQuantity], [IsDeleted])
        SELECT
            sol.[SalesOrderLineID],
            sol.[ProductID],
            sol.[OrderedQuantity],
            sol.[IsDeleted]
        FROM [sales].[SalesOrderLine] AS sol WITH (UPDLOCK, HOLDLOCK)
        INNER JOIN @OrderLineTotals AS olt
            ON olt.[SalesOrderLineID] = sol.[SalesOrderLineID]
        ORDER BY sol.[SalesOrderLineID] ASC;

        IF EXISTS (SELECT 1 FROM @LockSol WHERE [IsDeleted] = 1)
            THROW 52009, 'Delivery references a soft-deleted SalesOrderLine.', 1;

        -- Prevent aggregate over-dispatch across all active non-cancelled deliveries
        IF EXISTS
        (
            SELECT 1
            FROM @OrderLineTotals AS olt
            INNER JOIN @LockSol AS ls
                ON ls.[SalesOrderLineID] = olt.[SalesOrderLineID]
            OUTER APPLY
            (
                SELECT ISNULL(SUM(dl.[DispatchedQuantity]), 0) AS [OtherDispatchedQty]
                FROM [logistics].[Delivery] AS d WITH (HOLDLOCK)
                INNER JOIN [logistics].[DeliveryLine] AS dl WITH (HOLDLOCK)
                    ON d.[DeliveryID]   = dl.[DeliveryID]
                   AND d.[SalesOrderID] = dl.[SalesOrderID]
                WHERE dl.[SalesOrderLineID] = olt.[SalesOrderLineID]
                  AND d.[DeliveryID] <> @DeliveryID
                  AND d.[IsDeleted]  = 0
                  AND dl.[IsDeleted] = 0
                  AND d.[DeliveryStatus] IN ('Dispatched', 'InTransit', 'Delivered', 'PartiallyDelivered', 'Failed', 'Returned')
            ) AS prev
            WHERE (prev.[OtherDispatchedQty] + olt.[ThisDispatchQty]) > ls.[OrderedQuantity]
        )
            THROW 52012, 'Cumulative dispatched quantity across deliveries would exceed SalesOrderLine.OrderedQuantity.', 1;

        /* 5. Pre-aggregate by InventoryLotID & lock Lot + Balance in ascending key order */
        DECLARE @LotTotals TABLE
        (
            [InventoryLotID]  BIGINT        NOT NULL PRIMARY KEY,
            [ThisDispatchQty] DECIMAL(18,3) NOT NULL
        );

        INSERT INTO @LotTotals ([InventoryLotID], [ThisDispatchQty])
        SELECT [InventoryLotID], SUM([DispatchedQuantity])
        FROM @Lines
        GROUP BY [InventoryLotID];

        -- Lock InventoryLot rows in ascending InventoryLotID order
        DECLARE @LockedLots TABLE
        (
            [InventoryLotID]       BIGINT NOT NULL PRIMARY KEY,
            [ProductID]            INT    NOT NULL,
            [DistributionCentreID] INT    NOT NULL,
            [ExpiryDate]           DATE   NULL
        );

        INSERT INTO @LockedLots ([InventoryLotID], [ProductID], [DistributionCentreID], [ExpiryDate])
        SELECT
            il.[InventoryLotID],
            il.[ProductID],
            il.[DistributionCentreID],
            il.[ExpiryDate]
        FROM [inventory].[InventoryLot] AS il WITH (UPDLOCK, HOLDLOCK)
        INNER JOIN @LotTotals AS lt
            ON lt.[InventoryLotID] = il.[InventoryLotID]
        ORDER BY il.[InventoryLotID] ASC;

        -- Validate every line's lot matches ProductID and Delivery.DistributionCentreID
        IF EXISTS
        (
            SELECT 1
            FROM @Lines AS l
            INNER JOIN @LockSol AS ls
                ON ls.[SalesOrderLineID] = l.[SalesOrderLineID]
            LEFT JOIN @LockedLots AS ll
                ON ll.[InventoryLotID] = l.[InventoryLotID]
            WHERE ll.[InventoryLotID] IS NULL
               OR ll.[ProductID] <> ls.[ProductID]
               OR ll.[DistributionCentreID] <> @DistributionCentreID
        )
            THROW 52013, 'InventoryLot is missing or does not match the line ProductID and Delivery DistributionCentreID.', 1;

        IF @AllowExpiredLot = 0
           AND EXISTS
           (
               SELECT 1
               FROM @LockedLots
               WHERE [ExpiryDate] IS NOT NULL
                 AND [ExpiryDate] < CAST(@NowUtc AS DATE)
           )
            THROW 52014, 'Expired InventoryLot cannot be dispatched when @AllowExpiredLot = 0.', 1;

        -- Lock InventoryBalance rows in ascending InventoryLotID order & verify AvailableQuantity
        IF EXISTS
        (
            SELECT 1
            FROM @LotTotals AS lt
            LEFT JOIN [inventory].[InventoryBalance] AS ib WITH (UPDLOCK, HOLDLOCK)
                ON ib.[InventoryLotID] = lt.[InventoryLotID]
            WHERE ib.[InventoryLotID] IS NULL
               OR (ib.[OnHandQuantity] - ib.[ReservedQuantity]) < lt.[ThisDispatchQty]
        )
            THROW 52015, 'Insufficient AvailableQuantity (or missing InventoryBalance) for dispatch; ReservedQuantity is protected.', 1;

        /* 6. Insert signed SalesFulfilment ledger entries (set-based, atomic) */
        INSERT INTO [inventory].[InventoryTransaction]
        (
            [InventoryLotID],
            [MovementType],
            [QuantityChange],
            [SourceDocumentType],
            [SourceDocumentID],
            [SourceDocumentLineID],
            [PostingReference],
            [OccurredAtUtc],
            [CreatedBy],
            [Notes]
        )
        SELECT
            l.[InventoryLotID],
            'SalesFulfilment',
            -l.[DispatchedQuantity],
            'SalesOrder',
            l.[SalesOrderID],
            l.[SalesOrderLineID],
            CONCAT('DLV:', @DeliveryID, ':', l.[DeliveryLineID]),
            @NowUtc,
            @DispatchedBy,
            CONCAT(N'Dispatched via DeliveryID=', @DeliveryID, N', DeliveryLineID=', l.[DeliveryLineID], N'.')
        FROM @Lines AS l
        ORDER BY l.[DeliveryLineID] ASC;

        SET @LedgerRowsInserted = @@ROWCOUNT;

        /* 7. Decrement InventoryBalance.OnHandQuantity (ReservedQuantity untouched) */
        UPDATE ib
        SET
            ib.[OnHandQuantity]    = ib.[OnHandQuantity] - lt.[ThisDispatchQty],
            ib.[LastMovementAtUtc] = @NowUtc,
            ib.[ModifiedAtUtc]     = @NowUtc
        FROM [inventory].[InventoryBalance] AS ib
        INNER JOIN @LotTotals AS lt
            ON lt.[InventoryLotID] = ib.[InventoryLotID];

        /* 8. Transition Delivery status and append immutable DeliveryEvent */
        UPDATE [logistics].[Delivery]
        SET
            [DeliveryStatus]  = 'Dispatched',
            [DispatchedAtUtc] = @NowUtc,
            [ModifiedAtUtc]   = @NowUtc
        WHERE [DeliveryID] = @DeliveryID
          AND [DeliveryStatus] IN ('Planned', 'Picking');

        IF @@ROWCOUNT <> 1
            THROW 52016, 'Delivery status changed during dispatch. Transaction rolled back.', 1;

        INSERT INTO [logistics].[DeliveryEvent]
            ([DeliveryID], [EventStatus], [OccurredAtUtc], [RecordedBy], [Notes])
        VALUES
            (@DeliveryID, 'Dispatched', @NowUtc, @DispatchedBy,
             CONCAT('Dispatched ', @LedgerRowsInserted, ' line(s); inventory deducted.'));

        COMMIT TRANSACTION;

        SELECT
            @DeliveryID AS [DeliveryID],
            CAST('Dispatched' AS VARCHAR(25)) AS [DispatchResult],
            @LedgerRowsInserted AS [LedgerRowsInserted],
            @NowUtc AS [DispatchedAtUtc];
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO
