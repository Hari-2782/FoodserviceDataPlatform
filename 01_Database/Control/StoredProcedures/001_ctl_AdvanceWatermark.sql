/*
    Procedure    : [ctl].[usp_AdvanceWatermark]
    Database     : DE_FOOD_CONTROL
    Purpose      : Atomically advance an active ETL watermark row strictly from a reconciled,
                   succeeded batch belonging to the same pipeline, preventing regression and
                   concurrent overwrite races via UPDLOCK/HOLDLOCK.

    Guarantees   :
        - Database-enforced (table CHECK/FK): non-blank source identifiers, valid strategy
          columns, FK_Watermark_Pipeline, FK_Watermark_LastReconciledBatch, and non-null
          LastReconciledBatchID once any watermark value is recorded.
        - Procedure-enforced (transactional): BatchRun.Status = 'Succeeded', matching
          PipelineID, zero failed Error/Critical DataQualityResult rows, row lock during
          advancement, and monotonic non-regression per ExtractionStrategy.

    Error Codes  : 53001 - 53010
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [ctl].[usp_AdvanceWatermark]
    @WatermarkID     INT,
    @BatchID         BIGINT,
    @NewWatermarkUtc DATETIME2(3) = NULL,
    @NewSecondaryKey BIGINT       = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @WatermarkID IS NULL OR @WatermarkID <= 0
        THROW 53001, 'A valid positive WatermarkID is required.', 1;

    IF @BatchID IS NULL OR @BatchID <= 0
        THROW 53001, 'A valid positive BatchID is required.', 1;

    DECLARE
        @PipelineID         INT,
        @ExtractionStrategy VARCHAR(20),
        @CurWatermarkUtc    DATETIME2(3),
        @CurSecondaryKey    BIGINT,
        @IsActive           BIT,
        @BatchPipelineID    INT,
        @BatchStatus        VARCHAR(20),
        @NowUtc             DATETIME2(3) = SYSUTCDATETIME();

    BEGIN TRY
        BEGIN TRANSACTION;

        /* 1. Serialize concurrent watermark advancement on the target row */
        SELECT
            @PipelineID         = w.[PipelineID],
            @ExtractionStrategy = w.[ExtractionStrategy],
            @CurWatermarkUtc    = w.[LastWatermarkUtc],
            @CurSecondaryKey    = w.[LastSecondaryKey],
            @IsActive           = w.[IsActive]
        FROM [ctl].[Watermark] AS w WITH (UPDLOCK, HOLDLOCK)
        WHERE w.[WatermarkID] = @WatermarkID;

        IF @ExtractionStrategy IS NULL
            THROW 53002, 'Watermark row was not found.', 1;

        IF @IsActive = 0
            THROW 53002, 'Inactive watermark rows cannot be advanced.', 1;

        /* 2. Validate batch exists, succeeded, and owns this watermark's pipeline */
        SELECT
            @BatchPipelineID = b.[PipelineID],
            @BatchStatus     = b.[Status]
        FROM [ctl].[BatchRun] AS b WITH (HOLDLOCK)
        WHERE b.[BatchID] = @BatchID;

        IF @BatchStatus IS NULL
            THROW 53003, 'BatchRun was not found.', 1;

        IF @BatchStatus <> 'Succeeded'
            THROW 53003, 'Watermark advancement requires BatchRun.Status = Succeeded.', 1;

        IF @BatchPipelineID <> @PipelineID
            THROW 53004, 'BatchRun.PipelineID does not match Watermark.PipelineID.', 1;

        /* 3. Reject advancement if any Error or Critical DQ/reconciliation check failed */
        IF EXISTS
        (
            SELECT 1
            FROM [ctl].[DataQualityResult] AS dq WITH (HOLDLOCK)
            WHERE dq.[BatchID] = @BatchID
              AND dq.[Passed]  = 0
              AND dq.[Severity] IN ('Error', 'Critical')
        )
            THROW 53005, 'Watermark advancement blocked: failed Error or Critical DataQualityResult records exist for this BatchID.', 1;

        /* 4. Strategy-specific required arguments & monotonic non-regression */
        IF @ExtractionStrategy = 'COMPOSITE_TS_PK'
        BEGIN
            IF @NewWatermarkUtc IS NULL OR @NewSecondaryKey IS NULL
                THROW 53006, 'COMPOSITE_TS_PK requires both @NewWatermarkUtc and @NewSecondaryKey.', 1;

            IF @CurWatermarkUtc IS NOT NULL AND (
                @NewWatermarkUtc < @CurWatermarkUtc
                OR (@NewWatermarkUtc = @CurWatermarkUtc AND @NewSecondaryKey < ISNULL(@CurSecondaryKey, -9223372036854775808))
            )
                THROW 53007, 'Watermark regression rejected for COMPOSITE_TS_PK.', 1;
        END
        ELSE IF @ExtractionStrategy = 'MONOTONIC_PK'
        BEGIN
            IF @NewSecondaryKey IS NULL
                THROW 53006, 'MONOTONIC_PK requires @NewSecondaryKey.', 1;

            IF @CurSecondaryKey IS NOT NULL AND @NewSecondaryKey < @CurSecondaryKey
                THROW 53007, 'Watermark regression rejected for MONOTONIC_PK.', 1;
        END
        ELSE IF @ExtractionStrategy = 'FULL_HASH'
        BEGIN
            IF @NewWatermarkUtc IS NOT NULL AND @CurWatermarkUtc IS NOT NULL AND @NewWatermarkUtc < @CurWatermarkUtc
                THROW 53007, 'Watermark timestamp regression rejected for FULL_HASH.', 1;
        END
        ELSE
        BEGIN
            THROW 53008, 'Unsupported ExtractionStrategy on Watermark row.', 1;
        END;

        /* 5. Atomic update */
        UPDATE [ctl].[Watermark]
        SET
            [LastWatermarkUtc]      = CASE
                                          WHEN @ExtractionStrategy = 'MONOTONIC_PK' THEN [LastWatermarkUtc]
                                          ELSE COALESCE(@NewWatermarkUtc, [LastWatermarkUtc])
                                      END,
            [LastSecondaryKey]      = CASE
                                          WHEN @ExtractionStrategy = 'FULL_HASH' THEN [LastSecondaryKey]
                                          ELSE @NewSecondaryKey
                                      END,
            [LastReconciledBatchID] = @BatchID,
            [ModifiedAtUtc]         = @NowUtc
        WHERE [WatermarkID] = @WatermarkID;

        IF @@ROWCOUNT <> 1
            THROW 53009, 'Watermark row changed unexpectedly during advancement.', 1;

        COMMIT TRANSACTION;

        SELECT
            @WatermarkID AS [WatermarkID],
            @ExtractionStrategy AS [ExtractionStrategy],
            CASE
                WHEN @ExtractionStrategy = 'MONOTONIC_PK' THEN @CurWatermarkUtc
                ELSE COALESCE(@NewWatermarkUtc, @CurWatermarkUtc)
            END AS [LastWatermarkUtc],
            CASE
                WHEN @ExtractionStrategy = 'FULL_HASH' THEN @CurSecondaryKey
                ELSE @NewSecondaryKey
            END AS [LastSecondaryKey],
            @BatchID AS [LastReconciledBatchID],
            CAST('Advanced' AS VARCHAR(20)) AS [AdvanceResult];
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO
