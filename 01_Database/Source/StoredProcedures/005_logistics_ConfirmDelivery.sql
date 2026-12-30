/*
    Procedure    : [logistics].[usp_ConfirmDelivery]
    Purpose      : Record delivery outcome (Delivered, PartiallyDelivered, Failed, Returned),
                   line-level delivered/returned quantities, PoD/failure details, and append
                   an immutable logistics.DeliveryEvent row.
                   NEVER modifies inventory.InventoryBalance or inventory.InventoryTransaction.

    JSON Format  : @LineOutcomesJson (required for PartiallyDelivered/Returned; optional for Delivered/Failed):
                   [
                     {
                       "DeliveryLineID": 101,
                       "DeliveredQuantity": 6.000,
                       "ReturnedQuantity": 2.000,
                       "LineExceptionReason": "Short delivered"
                     }
                   ]
                   Strict validation rejects malformed JSON, non-arrays, empty arrays, missing
                   required keys, duplicate/unknown/foreign/missing IDs, non-numeric or negative
                   values, >3 decimal places (raw string check before casting), and
                   DeliveredQuantity + ReturnedQuantity > DispatchedQuantity.

    Idempotency  : If DeliveryStatus already equals @OutcomeStatus, validates header details
                   (when supplied) and line quantities (when JSON supplied) match identically
                   before returning AlreadyConfirmed; otherwise throws 52036.

    Error Codes  : 52030 - 52059
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [logistics].[usp_ConfirmDelivery]
    @DeliveryID          BIGINT,
    @OutcomeStatus       VARCHAR(25),
    @LineOutcomesJson    NVARCHAR(MAX) = NULL,
    @ProofOfDeliveryRef  VARCHAR(120)  = NULL,
    @ReceivedByName      VARCHAR(120)  = NULL,
    @FailureReason       VARCHAR(200)  = NULL,
    @ConfirmedBy         NVARCHAR(128) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @DeliveryID IS NULL OR @DeliveryID <= 0
        THROW 52030, 'A valid positive DeliveryID is required.', 1;

    SET @OutcomeStatus = NULLIF(LTRIM(RTRIM(@OutcomeStatus)), '');
    IF @OutcomeStatus IS NULL OR @OutcomeStatus NOT IN ('Delivered', 'PartiallyDelivered', 'Failed', 'Returned')
        THROW 52031, 'OutcomeStatus must be Delivered, PartiallyDelivered, Failed, or Returned.', 1;

    SET @ProofOfDeliveryRef = NULLIF(LTRIM(RTRIM(@ProofOfDeliveryRef)), '');
    SET @ReceivedByName     = NULLIF(LTRIM(RTRIM(@ReceivedByName)), '');
    SET @FailureReason      = NULLIF(LTRIM(RTRIM(@FailureReason)), '');
    SET @ConfirmedBy        = COALESCE(NULLIF(LTRIM(RTRIM(@ConfirmedBy)), N''), ORIGINAL_LOGIN());

    IF @OutcomeStatus = 'Failed' AND @FailureReason IS NULL
        THROW 52037, 'FailureReason is required and cannot be blank when OutcomeStatus = Failed.', 1;

    IF @OutcomeStatus IN ('PartiallyDelivered', 'Returned') AND NULLIF(LTRIM(RTRIM(@LineOutcomesJson)), N'') IS NULL
        THROW 52042, 'LineOutcomesJson is required for PartiallyDelivered and Returned outcomes.', 1;

    /* Pre-parse & strictly validate JSON payload before entering transaction */
    DECLARE @ParsedRaw TABLE
    (
        [ElemIndex]           INT           NOT NULL PRIMARY KEY,
        [RawDeliveryLineID]   NVARCHAR(100) NULL,
        [TypeDeliveryLineID]  INT           NULL,
        [RawDeliveredQty]     NVARCHAR(100) NULL,
        [TypeDeliveredQty]    INT           NULL,
        [RawReturnedQty]      NVARCHAR(100) NULL,
        [TypeReturnedQty]     INT           NULL,
        [LineExceptionReason] VARCHAR(200)  NULL
    );

    DECLARE @ParsedLines TABLE
    (
        [DeliveryLineID]      BIGINT        NOT NULL PRIMARY KEY,
        [DeliveredQuantity]   DECIMAL(18,3) NOT NULL,
        [ReturnedQuantity]    DECIMAL(18,3) NOT NULL,
        [LineExceptionReason] VARCHAR(200)  NULL
    );

    IF NULLIF(LTRIM(RTRIM(@LineOutcomesJson)), N'') IS NOT NULL
    BEGIN
        IF ISJSON(@LineOutcomesJson) <> 1
            THROW 52040, 'LineOutcomesJson is not valid JSON.', 1;

        IF LEFT(LTRIM(@LineOutcomesJson), 1) <> N'['
            THROW 52041, 'LineOutcomesJson root must be a JSON array.', 1;

        INSERT INTO @ParsedRaw
        (
            [ElemIndex],
            [RawDeliveryLineID],  [TypeDeliveryLineID],
            [RawDeliveredQty],    [TypeDeliveredQty],
            [RawReturnedQty],     [TypeReturnedQty],
            [LineExceptionReason]
        )
        SELECT
            TRY_CAST(arr.[key] AS INT),
            p_id.[value],  p_id.[type],
            p_del.[value], p_del.[type],
            p_ret.[value], p_ret.[type],
            NULLIF(LTRIM(RTRIM(JSON_VALUE(arr.[value], '$.LineExceptionReason'))), '')
        FROM OPENJSON(@LineOutcomesJson) AS arr
        OUTER APPLY (SELECT [value], [type] FROM OPENJSON(arr.[value]) WHERE [key] = N'DeliveryLineID') AS p_id
        OUTER APPLY (SELECT [value], [type] FROM OPENJSON(arr.[value]) WHERE [key] = N'DeliveredQuantity') AS p_del
        OUTER APPLY (SELECT [value], [type] FROM OPENJSON(arr.[value]) WHERE [key] = N'ReturnedQuantity') AS p_ret;

        IF NOT EXISTS (SELECT 1 FROM @ParsedRaw)
            THROW 52042, 'LineOutcomesJson array cannot be empty.', 1;

        -- Validate required fields are JSON numbers (type = 2) and non-null
        IF EXISTS
        (
            SELECT 1 FROM @ParsedRaw
            WHERE [TypeDeliveryLineID] <> 2 OR [TypeDeliveryLineID] IS NULL
               OR [TypeDeliveredQty]   <> 2 OR [TypeDeliveredQty]   IS NULL
               OR [TypeReturnedQty]    <> 2 OR [TypeReturnedQty]    IS NULL
        )
            THROW 52043, 'Each JSON line must contain numeric DeliveryLineID, DeliveredQuantity, and ReturnedQuantity fields.', 1;

        -- Validate DeliveryLineID is a positive whole integer (no decimals, no sign, no exponent)
        IF EXISTS
        (
            SELECT 1 FROM @ParsedRaw
            WHERE [RawDeliveryLineID] LIKE N'%[^0-9]%'
               OR TRY_CAST([RawDeliveryLineID] AS BIGINT) IS NULL
               OR TRY_CAST([RawDeliveryLineID] AS BIGINT) <= 0
        )
            THROW 52043, 'DeliveryLineID must be a positive integer.', 1;

        -- Reject duplicates before PK insert
        IF EXISTS
        (
            SELECT TRY_CAST([RawDeliveryLineID] AS BIGINT)
            FROM @ParsedRaw
            GROUP BY TRY_CAST([RawDeliveryLineID] AS BIGINT)
            HAVING COUNT(*) > 1
        )
            THROW 52044, 'Duplicate DeliveryLineID detected in LineOutcomesJson.', 1;

        -- Strict raw-string decimal validation: non-negative, no scientific notation, max 3 decimal places
        IF EXISTS
        (
            SELECT 1 FROM @ParsedRaw
            WHERE [RawDeliveredQty] LIKE N'%[^0-9.]%'
               OR (LEN([RawDeliveredQty]) - LEN(REPLACE([RawDeliveredQty], N'.', N''))) > 1
               OR LEFT([RawDeliveredQty], 1) = N'.'
               OR RIGHT([RawDeliveredQty], 1) = N'.'
               OR (CHARINDEX(N'.', [RawDeliveredQty]) > 0
                   AND LEN(SUBSTRING([RawDeliveredQty], CHARINDEX(N'.', [RawDeliveredQty]) + 1, 100)) > 3)
               OR TRY_CAST([RawDeliveredQty] AS DECIMAL(18,3)) IS NULL
               OR [RawReturnedQty] LIKE N'%[^0-9.]%'
               OR (LEN([RawReturnedQty]) - LEN(REPLACE([RawReturnedQty], N'.', N''))) > 1
               OR LEFT([RawReturnedQty], 1) = N'.'
               OR RIGHT([RawReturnedQty], 1) = N'.'
               OR (CHARINDEX(N'.', [RawReturnedQty]) > 0
                   AND LEN(SUBSTRING([RawReturnedQty], CHARINDEX(N'.', [RawReturnedQty]) + 1, 100)) > 3)
               OR TRY_CAST([RawReturnedQty] AS DECIMAL(18,3)) IS NULL
        )
            THROW 52045, 'DeliveredQuantity and ReturnedQuantity must be non-negative numbers with at most 3 decimal places (no scientific notation).', 1;

        INSERT INTO @ParsedLines ([DeliveryLineID], [DeliveredQuantity], [ReturnedQuantity], [LineExceptionReason])
        SELECT
            CAST([RawDeliveryLineID] AS BIGINT),
            CAST([RawDeliveredQty] AS DECIMAL(18,3)),
            CAST([RawReturnedQty] AS DECIMAL(18,3)),
            [LineExceptionReason]
        FROM @ParsedRaw;
    END;

    DECLARE
        @CurrentStatus      VARCHAR(25),
        @IsDeleted          BIT,
        @ExistingPoD        VARCHAR(120),
        @ExistingReceivedBy VARCHAR(120),
        @ExistingFailure    VARCHAR(200),
        @NowUtc             DATETIME2(3) = SYSUTCDATETIME(),
        @LinesUpdated       INT = 0;

    BEGIN TRY
        BEGIN TRANSACTION;

        /* 1. Lock Delivery header */
        SELECT
            @CurrentStatus      = d.[DeliveryStatus],
            @IsDeleted          = d.[IsDeleted],
            @ExistingPoD        = d.[ProofOfDeliveryRef],
            @ExistingReceivedBy = d.[ReceivedByName],
            @ExistingFailure    = d.[FailureReason]
        FROM [logistics].[Delivery] AS d WITH (UPDLOCK, HOLDLOCK)
        WHERE d.[DeliveryID] = @DeliveryID;

        IF @CurrentStatus IS NULL OR @IsDeleted = 1
            THROW 52032, 'Delivery was not found or is deleted.', 1;

        /* 2. Load active delivery lines */
        DECLARE @ActiveLines TABLE
        (
            [DeliveryLineID]     BIGINT        NOT NULL PRIMARY KEY,
            [DispatchedQuantity] DECIMAL(18,3) NOT NULL,
            [DeliveredQuantity]  DECIMAL(18,3) NOT NULL,
            [ReturnedQuantity]   DECIMAL(18,3) NOT NULL,
            [LineExceptionReason] VARCHAR(200) NULL
        );

        INSERT INTO @ActiveLines ([DeliveryLineID], [DispatchedQuantity], [DeliveredQuantity], [ReturnedQuantity], [LineExceptionReason])
        SELECT
            dl.[DeliveryLineID],
            dl.[DispatchedQuantity],
            dl.[DeliveredQuantity],
            dl.[ReturnedQuantity],
            dl.[LineExceptionReason]
        FROM [logistics].[DeliveryLine] AS dl WITH (UPDLOCK, HOLDLOCK)
        WHERE dl.[DeliveryID] = @DeliveryID
          AND dl.[IsDeleted]  = 0;

        IF NOT EXISTS (SELECT 1 FROM @ActiveLines)
            THROW 52033, 'Delivery has no active delivery lines.', 1;

        /* 3. Strict idempotency / terminal-conflict check */
        IF @CurrentStatus = @OutcomeStatus
        BEGIN
            -- Verify header confirmation fields match when explicitly provided
            IF (@ProofOfDeliveryRef IS NOT NULL AND ISNULL(@ExistingPoD, '') <> @ProofOfDeliveryRef)
               OR (@ReceivedByName IS NOT NULL AND ISNULL(@ExistingReceivedBy, '') <> @ReceivedByName)
               OR (@FailureReason IS NOT NULL AND ISNULL(@ExistingFailure, '') <> @FailureReason)
            BEGIN
                THROW 52036, 'IDEMPOTENCY MISMATCH: Delivery already has this OutcomeStatus, but supplied header details differ.', 1;
            END;

            -- Verify line quantities match when JSON was provided
            IF EXISTS (SELECT 1 FROM @ParsedLines)
            BEGIN
                IF EXISTS (SELECT 1 FROM @ParsedLines pl LEFT JOIN @ActiveLines al ON al.DeliveryLineID = pl.DeliveryLineID WHERE al.DeliveryLineID IS NULL)
                    THROW 52036, 'IDEMPOTENCY MISMATCH: Supplied JSON contains unknown or foreign DeliveryLineID.', 1;

                IF EXISTS (SELECT 1 FROM @ActiveLines al LEFT JOIN @ParsedLines pl ON pl.DeliveryLineID = al.DeliveryLineID WHERE pl.DeliveryLineID IS NULL)
                    THROW 52036, 'IDEMPOTENCY MISMATCH: Supplied JSON omits one or more active delivery lines.', 1;

                IF EXISTS
                (
                    SELECT 1
                    FROM @ActiveLines al
                    INNER JOIN @ParsedLines pl ON pl.DeliveryLineID = al.DeliveryLineID
                    WHERE al.DeliveredQuantity <> pl.DeliveredQuantity
                       OR al.ReturnedQuantity  <> pl.ReturnedQuantity
                       OR (pl.LineExceptionReason IS NOT NULL AND ISNULL(al.LineExceptionReason, '') <> pl.LineExceptionReason)
                )
                    THROW 52036, 'IDEMPOTENCY MISMATCH: Delivery already confirmed, but supplied line quantities/reasons differ.', 1;
            END;

            COMMIT TRANSACTION;

            SELECT
                @DeliveryID AS [DeliveryID],
                CAST('AlreadyConfirmed' AS VARCHAR(25)) AS [ConfirmationResult],
                @OutcomeStatus AS [OutcomeStatus],
                CAST(0 AS INT) AS [LinesUpdated];
            RETURN;
        END;

        IF @CurrentStatus IN ('Delivered', 'PartiallyDelivered', 'Failed', 'Returned')
            THROW 52035, 'CONFLICTING OUTCOME: Delivery is already in a different terminal confirmation state.', 1;

        IF @CurrentStatus NOT IN ('Dispatched', 'InTransit')
            THROW 52034, 'Only Dispatched or InTransit deliveries can be confirmed.', 1;

        /* 4. Build final target line outcomes */
        DECLARE @TargetLines TABLE
        (
            [DeliveryLineID]      BIGINT        NOT NULL PRIMARY KEY,
            [DispatchedQuantity]  DECIMAL(18,3) NOT NULL,
            [DeliveredQuantity]   DECIMAL(18,3) NOT NULL,
            [ReturnedQuantity]    DECIMAL(18,3) NOT NULL,
            [LineExceptionReason] VARCHAR(200)  NULL
        );

        IF EXISTS (SELECT 1 FROM @ParsedLines)
        BEGIN
            IF EXISTS (SELECT 1 FROM @ParsedLines pl LEFT JOIN @ActiveLines al ON al.DeliveryLineID = pl.DeliveryLineID WHERE al.DeliveryLineID IS NULL)
                THROW 52046, 'LineOutcomesJson contains an unknown, foreign, or soft-deleted DeliveryLineID.', 1;

            IF EXISTS (SELECT 1 FROM @ActiveLines al LEFT JOIN @ParsedLines pl ON pl.DeliveryLineID = al.DeliveryLineID WHERE pl.DeliveryLineID IS NULL)
                THROW 52047, 'LineOutcomesJson must include every active line on the delivery.', 1;

            INSERT INTO @TargetLines
            SELECT
                al.[DeliveryLineID],
                al.[DispatchedQuantity],
                pl.[DeliveredQuantity],
                pl.[ReturnedQuantity],
                pl.[LineExceptionReason]
            FROM @ActiveLines al
            INNER JOIN @ParsedLines pl ON pl.[DeliveryLineID] = al.[DeliveryLineID];
        END
        ELSE IF @OutcomeStatus = 'Delivered'
        BEGIN
            INSERT INTO @TargetLines
            SELECT [DeliveryLineID], [DispatchedQuantity], [DispatchedQuantity], 0, NULL
            FROM @ActiveLines;
        END
        ELSE IF @OutcomeStatus = 'Failed'
        BEGIN
            INSERT INTO @TargetLines
            SELECT [DeliveryLineID], [DispatchedQuantity], 0, 0, @FailureReason
            FROM @ActiveLines;
        END;

        /* 5. Quantity conservation & outcome-specific rules */
        IF EXISTS (SELECT 1 FROM @TargetLines WHERE ([DeliveredQuantity] + [ReturnedQuantity]) > [DispatchedQuantity])
            THROW 52048, 'DeliveredQuantity + ReturnedQuantity cannot exceed DispatchedQuantity.', 1;

        IF @OutcomeStatus = 'Delivered'
           AND EXISTS (SELECT 1 FROM @TargetLines WHERE [DeliveredQuantity] <> [DispatchedQuantity] OR [ReturnedQuantity] <> 0)
            THROW 52049, 'Delivered outcome requires DeliveredQuantity = DispatchedQuantity and ReturnedQuantity = 0 on every active line.', 1;

        IF @OutcomeStatus = 'PartiallyDelivered'
           AND (
               (SELECT ISNULL(SUM([DeliveredQuantity]), 0) FROM @TargetLines) <= 0
               OR NOT EXISTS (SELECT 1 FROM @TargetLines WHERE [DeliveredQuantity] < [DispatchedQuantity])
           )
            THROW 52049, 'PartiallyDelivered outcome requires total DeliveredQuantity > 0 and at least one line with DeliveredQuantity < DispatchedQuantity.', 1;

        IF @OutcomeStatus = 'Failed'
           AND EXISTS (SELECT 1 FROM @TargetLines WHERE [DeliveredQuantity] <> 0)
            THROW 52049, 'Failed outcome requires DeliveredQuantity = 0 on every active line.', 1;

        IF @OutcomeStatus = 'Returned'
           AND (SELECT ISNULL(SUM([ReturnedQuantity]), 0) FROM @TargetLines) <= 0
            THROW 52049, 'Returned outcome requires total ReturnedQuantity > 0.', 1;

        /* 6. Apply updates (ZERO inventory writes) */
        UPDATE dl
        SET
            dl.[DeliveredQuantity]   = tl.[DeliveredQuantity],
            dl.[ReturnedQuantity]    = tl.[ReturnedQuantity],
            dl.[LineExceptionReason] = COALESCE(tl.[LineExceptionReason], dl.[LineExceptionReason]),
            dl.[ModifiedAtUtc]       = @NowUtc
        FROM [logistics].[DeliveryLine] AS dl
        INNER JOIN @TargetLines AS tl
            ON tl.[DeliveryLineID] = dl.[DeliveryLineID]
        WHERE dl.[DeliveryID] = @DeliveryID
          AND dl.[IsDeleted]  = 0;

        SET @LinesUpdated = @@ROWCOUNT;

        UPDATE [logistics].[Delivery]
        SET
            [DeliveryStatus]     = @OutcomeStatus,
            [DeliveredAtUtc]     = CASE WHEN @OutcomeStatus = 'Delivered' THEN @NowUtc ELSE [DeliveredAtUtc] END,
            [ProofOfDeliveryRef] = COALESCE(@ProofOfDeliveryRef, [ProofOfDeliveryRef]),
            [ReceivedByName]     = COALESCE(@ReceivedByName, [ReceivedByName]),
            [FailureReason]      = CASE WHEN @OutcomeStatus = 'Failed' THEN @FailureReason ELSE [FailureReason] END,
            [ModifiedAtUtc]      = @NowUtc
        WHERE [DeliveryID] = @DeliveryID
          AND [DeliveryStatus] IN ('Dispatched', 'InTransit');

        IF @@ROWCOUNT <> 1
            THROW 52050, 'Delivery status changed during confirmation. Transaction rolled back.', 1;

        INSERT INTO [logistics].[DeliveryEvent]
            ([DeliveryID], [EventStatus], [OccurredAtUtc], [RecordedBy], [Notes])
        VALUES
            (@DeliveryID, @OutcomeStatus, @NowUtc, @ConfirmedBy,
             COALESCE(@FailureReason, CONCAT('Confirmed ', @OutcomeStatus, ' (', @LinesUpdated, ' line(s)).')));

        COMMIT TRANSACTION;

        SELECT
            @DeliveryID AS [DeliveryID],
            CAST('Confirmed' AS VARCHAR(25)) AS [ConfirmationResult],
            @OutcomeStatus AS [OutcomeStatus],
            @LinesUpdated AS [LinesUpdated];
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO
