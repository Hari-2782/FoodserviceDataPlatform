/*
    Integration Test : 007_control_watermark_tests.sql
    Target Database  : DE_FOOD_CONTROL_TEST ONLY (strictly refuses DE_FOOD_CONTROL)
    Purpose          : Regression test suite for [ctl].[usp_AdvanceWatermark] covering all 7
                       required composite watermark advancement and rejection scenarios:
                         1. Higher timestamp with lower secondary key -> ACCEPTED
                         2. Same timestamp with higher secondary key  -> ACCEPTED
                         3. Same timestamp with lower secondary key   -> REJECTED (53007)
                         4. Failed BatchRun                           -> REJECTED (53003)
                         5. Failed Critical/Error DQ result           -> REJECTED (53005)
                         6. Repeated watermark value (new Succeeded)  -> ACCEPTED + LastReconciledBatchID updated
                         7. NULL secondary key on COMPOSITE_TS_PK     -> REJECTED (53006)
                       Verifies every rejected call leaves watermark values unchanged.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;

IF DB_NAME() <> N'DE_FOOD_CONTROL_TEST'
BEGIN
    DECLARE @DbMsg NVARCHAR(300) =
        N'SAFETY ABORT: 007_control_watermark_tests.sql must run ONLY against DE_FOOD_CONTROL_TEST (connected: [' + DB_NAME() + N']).';
    THROW 50003, @DbMsg, 1;
END;

PRINT N'=== Running 007_control_watermark_tests.sql on DE_FOOD_CONTROL_TEST ===';

DECLARE
    @PipelineID  INT,
    @WatermarkID INT,
    @BatchOk1    BIGINT,
    @BatchOk2    BIGINT,
    @BatchOk3    BIGINT,
    @BatchFail   BIGINT,
    @BatchBadDq  BIGINT,
    @BatchOk4    BIGINT,
    @NowUtc      DATETIME2(3) = SYSUTCDATETIME(),
    @ErrNum      INT,
    @ActUtc      DATETIME2(3),
    @ActKey      BIGINT,
    @ActBatch    BIGINT,
    @Failures    INT = 0;

/* Clean up any prior leftover test rows strictly for TEST_WM_REG_PIPE */
DELETE dq
FROM [ctl].[DataQualityResult] dq
JOIN [ctl].[BatchRun] b ON b.[BatchID] = dq.[BatchID]
JOIN [ctl].[Pipeline] p ON p.[PipelineID] = b.[PipelineID]
WHERE p.[PipelineCode] = 'TEST_WM_REG_PIPE';

DELETE w
FROM [ctl].[Watermark] w
JOIN [ctl].[Pipeline] p ON p.[PipelineID] = w.[PipelineID]
WHERE p.[PipelineCode] = 'TEST_WM_REG_PIPE';

DELETE b
FROM [ctl].[BatchRun] b
JOIN [ctl].[Pipeline] p ON p.[PipelineID] = b.[PipelineID]
WHERE p.[PipelineCode] = 'TEST_WM_REG_PIPE';

DELETE FROM [ctl].[Pipeline] WHERE [PipelineCode] = 'TEST_WM_REG_PIPE';

/* Fixture setup */
INSERT INTO [ctl].[Pipeline] ([PipelineCode], [PipelineName], [TargetLayer], [SourceDatabase], [TargetDatabase])
VALUES ('TEST_WM_REG_PIPE', 'Watermark Regression Test Pipeline', 'Orchestration', N'DE_FOOD_SOURCE_DEV', N'DE_FOOD_DW_TEST');
SET @PipelineID = SCOPE_IDENTITY();

INSERT INTO [ctl].[BatchRun] ([PipelineID], [SourceDatabase], [TargetDatabase], [Status], [TriggerSource], [StartedAtUtc], [EndedAtUtc], [StagingRetainedUntilUtc])
VALUES (@PipelineID, N'DE_FOOD_SOURCE_DEV', N'DE_FOOD_DW_TEST', 'Succeeded', 'Test', @NowUtc, @NowUtc, DATEADD(DAY, 7, @NowUtc));
SET @BatchOk1 = SCOPE_IDENTITY();

INSERT INTO [ctl].[BatchRun] ([PipelineID], [SourceDatabase], [TargetDatabase], [Status], [TriggerSource], [StartedAtUtc], [EndedAtUtc], [StagingRetainedUntilUtc])
VALUES (@PipelineID, N'DE_FOOD_SOURCE_DEV', N'DE_FOOD_DW_TEST', 'Succeeded', 'Test', @NowUtc, @NowUtc, DATEADD(DAY, 7, @NowUtc));
SET @BatchOk2 = SCOPE_IDENTITY();

INSERT INTO [ctl].[BatchRun] ([PipelineID], [SourceDatabase], [TargetDatabase], [Status], [TriggerSource], [StartedAtUtc], [EndedAtUtc], [StagingRetainedUntilUtc])
VALUES (@PipelineID, N'DE_FOOD_SOURCE_DEV', N'DE_FOOD_DW_TEST', 'Succeeded', 'Test', @NowUtc, @NowUtc, DATEADD(DAY, 7, @NowUtc));
SET @BatchOk3 = SCOPE_IDENTITY();

INSERT INTO [ctl].[BatchRun] ([PipelineID], [SourceDatabase], [TargetDatabase], [Status], [TriggerSource], [StartedAtUtc], [EndedAtUtc], [StagingRetainedUntilUtc], [ErrorCode], [ErrorMessage])
VALUES (@PipelineID, N'DE_FOOD_SOURCE_DEV', N'DE_FOOD_DW_TEST', 'Failed', 'Test', @NowUtc, @NowUtc, NULL, 99999, N'Simulated batch failure');
SET @BatchFail = SCOPE_IDENTITY();

INSERT INTO [ctl].[BatchRun] ([PipelineID], [SourceDatabase], [TargetDatabase], [Status], [TriggerSource], [StartedAtUtc], [EndedAtUtc], [StagingRetainedUntilUtc])
VALUES (@PipelineID, N'DE_FOOD_SOURCE_DEV', N'DE_FOOD_DW_TEST', 'Succeeded', 'Test', @NowUtc, @NowUtc, DATEADD(DAY, 7, @NowUtc));
SET @BatchBadDq = SCOPE_IDENTITY();

INSERT INTO [ctl].[DataQualityResult] ([BatchID], [RuleCode], [RuleName], [TargetObject], [Severity], [Passed], [Details])
VALUES (@BatchBadDq, 'TEST_CRIT_FAIL', 'Simulated Critical DQ Failure', 'stg.SalesOrderLine', 'Critical', 0, N'Simulated critical failure');

INSERT INTO [ctl].[BatchRun] ([PipelineID], [SourceDatabase], [TargetDatabase], [Status], [TriggerSource], [StartedAtUtc], [EndedAtUtc], [StagingRetainedUntilUtc])
VALUES (@PipelineID, N'DE_FOOD_SOURCE_DEV', N'DE_FOOD_DW_TEST', 'Succeeded', 'Test', @NowUtc, @NowUtc, DATEADD(DAY, 7, @NowUtc));
SET @BatchOk4 = SCOPE_IDENTITY();

INSERT INTO [ctl].[Watermark] ([PipelineID], [SourceDatabase], [SourceSchema], [SourceTable], [ExtractionStrategy], [PrimaryWatermarkCol], [SecondaryKeyCol], [LookbackSeconds])
VALUES (@PipelineID, N'DE_FOOD_SOURCE_DEV', N'sales', N'TestCompositeTable', 'COMPOSITE_TS_PK', N'ModifiedAtUtc', N'TestID', 300);
SET @WatermarkID = SCOPE_IDENTITY();

/* Initial baseline advance: (2026-06-01T10:00:00.000, 100) */
EXEC [ctl].[usp_AdvanceWatermark]
    @WatermarkID     = @WatermarkID,
    @BatchID         = @BatchOk1,
    @NewWatermarkUtc = '2026-06-01T10:00:00.000',
    @NewSecondaryKey = 100;

/* --- TEST 1: Higher timestamp with lower secondary key -> ACCEPTED --- */
BEGIN TRY
    EXEC [ctl].[usp_AdvanceWatermark]
        @WatermarkID     = @WatermarkID,
        @BatchID         = @BatchOk2,
        @NewWatermarkUtc = '2026-06-01T10:00:01.000',
        @NewSecondaryKey = 5;

    SELECT @ActUtc = [LastWatermarkUtc], @ActKey = [LastSecondaryKey], @ActBatch = [LastReconciledBatchID]
    FROM [ctl].[Watermark] WHERE [WatermarkID] = @WatermarkID;

    IF @ActUtc = '2026-06-01T10:00:01.000' AND @ActKey = 5 AND @ActBatch = @BatchOk2
        PRINT N'TEST 1 PASS: Higher timestamp with lower secondary key accepted.';
    ELSE
    BEGIN
        PRINT N'TEST 1 FAIL: Unexpected watermark state after Test 1.';
        SET @Failures += 1;
    END;
END TRY
BEGIN CATCH
    PRINT N'TEST 1 FAIL: Unexpected error ' + CAST(ERROR_NUMBER() AS NVARCHAR(20)) + N': ' + ERROR_MESSAGE();
    SET @Failures += 1;
END CATCH;

/* --- TEST 2: Same timestamp with higher secondary key -> ACCEPTED --- */
BEGIN TRY
    EXEC [ctl].[usp_AdvanceWatermark]
        @WatermarkID     = @WatermarkID,
        @BatchID         = @BatchOk3,
        @NewWatermarkUtc = '2026-06-01T10:00:01.000',
        @NewSecondaryKey = 25;

    SELECT @ActUtc = [LastWatermarkUtc], @ActKey = [LastSecondaryKey], @ActBatch = [LastReconciledBatchID]
    FROM [ctl].[Watermark] WHERE [WatermarkID] = @WatermarkID;

    IF @ActUtc = '2026-06-01T10:00:01.000' AND @ActKey = 25 AND @ActBatch = @BatchOk3
        PRINT N'TEST 2 PASS: Same timestamp with higher secondary key accepted.';
    ELSE
    BEGIN
        PRINT N'TEST 2 FAIL: Unexpected watermark state after Test 2.';
        SET @Failures += 1;
    END;
END TRY
BEGIN CATCH
    PRINT N'TEST 2 FAIL: Unexpected error ' + CAST(ERROR_NUMBER() AS NVARCHAR(20)) + N': ' + ERROR_MESSAGE();
    SET @Failures += 1;
END CATCH;

/* --- TEST 3: Same timestamp with lower secondary key -> REJECTED (53007), unchanged --- */
SET @ErrNum = 0;
BEGIN TRY
    EXEC [ctl].[usp_AdvanceWatermark]
        @WatermarkID     = @WatermarkID,
        @BatchID         = @BatchOk4,
        @NewWatermarkUtc = '2026-06-01T10:00:01.000',
        @NewSecondaryKey = 24;
END TRY
BEGIN CATCH
    SET @ErrNum = ERROR_NUMBER();
END CATCH;

SELECT @ActUtc = [LastWatermarkUtc], @ActKey = [LastSecondaryKey], @ActBatch = [LastReconciledBatchID]
FROM [ctl].[Watermark] WHERE [WatermarkID] = @WatermarkID;

IF @ErrNum = 53007 AND @ActUtc = '2026-06-01T10:00:01.000' AND @ActKey = 25 AND @ActBatch = @BatchOk3
    PRINT N'TEST 3 PASS: Same timestamp with lower secondary key rejected with 53007; watermark unchanged.';
ELSE
BEGIN
    PRINT N'TEST 3 FAIL: Expected error 53007 and unchanged watermark; got err=' + CAST(@ErrNum AS NVARCHAR(20));
    SET @Failures += 1;
END;

/* --- TEST 4: Failed batch -> REJECTED (53003), unchanged --- */
SET @ErrNum = 0;
BEGIN TRY
    EXEC [ctl].[usp_AdvanceWatermark]
        @WatermarkID     = @WatermarkID,
        @BatchID         = @BatchFail,
        @NewWatermarkUtc = '2026-06-01T10:00:05.000',
        @NewSecondaryKey = 50;
END TRY
BEGIN CATCH
    SET @ErrNum = ERROR_NUMBER();
END CATCH;

SELECT @ActUtc = [LastWatermarkUtc], @ActKey = [LastSecondaryKey], @ActBatch = [LastReconciledBatchID]
FROM [ctl].[Watermark] WHERE [WatermarkID] = @WatermarkID;

IF @ErrNum = 53003 AND @ActUtc = '2026-06-01T10:00:01.000' AND @ActKey = 25 AND @ActBatch = @BatchOk3
    PRINT N'TEST 4 PASS: Failed batch rejected with 53003; watermark unchanged.';
ELSE
BEGIN
    PRINT N'TEST 4 FAIL: Expected error 53003 and unchanged watermark; got err=' + CAST(@ErrNum AS NVARCHAR(20));
    SET @Failures += 1;
END;

/* --- TEST 5: Failed Critical/Error DQ result -> REJECTED (53005), unchanged --- */
SET @ErrNum = 0;
BEGIN TRY
    EXEC [ctl].[usp_AdvanceWatermark]
        @WatermarkID     = @WatermarkID,
        @BatchID         = @BatchBadDq,
        @NewWatermarkUtc = '2026-06-01T10:00:05.000',
        @NewSecondaryKey = 50;
END TRY
BEGIN CATCH
    SET @ErrNum = ERROR_NUMBER();
END CATCH;

SELECT @ActUtc = [LastWatermarkUtc], @ActKey = [LastSecondaryKey], @ActBatch = [LastReconciledBatchID]
FROM [ctl].[Watermark] WHERE [WatermarkID] = @WatermarkID;

IF @ErrNum = 53005 AND @ActUtc = '2026-06-01T10:00:01.000' AND @ActKey = 25 AND @ActBatch = @BatchOk3
    PRINT N'TEST 5 PASS: Failed Critical/Error DQ batch rejected with 53005; watermark unchanged.';
ELSE
BEGIN
    PRINT N'TEST 5 FAIL: Expected error 53005 and unchanged watermark; got err=' + CAST(@ErrNum AS NVARCHAR(20));
    SET @Failures += 1;
END;

/* --- TEST 6: Repeated value -> ACCEPTED and LastReconciledBatchID updated --- */
BEGIN TRY
    EXEC [ctl].[usp_AdvanceWatermark]
        @WatermarkID     = @WatermarkID,
        @BatchID         = @BatchOk4,
        @NewWatermarkUtc = '2026-06-01T10:00:01.000',
        @NewSecondaryKey = 25;

    SELECT @ActUtc = [LastWatermarkUtc], @ActKey = [LastSecondaryKey], @ActBatch = [LastReconciledBatchID]
    FROM [ctl].[Watermark] WHERE [WatermarkID] = @WatermarkID;

    IF @ActUtc = '2026-06-01T10:00:01.000' AND @ActKey = 25 AND @ActBatch = @BatchOk4
        PRINT N'TEST 6 PASS: Repeated watermark value accepted and LastReconciledBatchID updated.';
    ELSE
    BEGIN
        PRINT N'TEST 6 FAIL: Repeated watermark value did not update LastReconciledBatchID as expected.';
        SET @Failures += 1;
    END;
END TRY
BEGIN CATCH
    PRINT N'TEST 6 FAIL: Unexpected error ' + CAST(ERROR_NUMBER() AS NVARCHAR(20)) + N': ' + ERROR_MESSAGE();
    SET @Failures += 1;
END CATCH;

/* --- TEST 7: NULL secondary key on composite watermark -> REJECTED (53006), unchanged --- */
SET @ErrNum = 0;
BEGIN TRY
    EXEC [ctl].[usp_AdvanceWatermark]
        @WatermarkID     = @WatermarkID,
        @BatchID         = @BatchOk4,
        @NewWatermarkUtc = '2026-06-01T10:00:02.000',
        @NewSecondaryKey = NULL;
END TRY
BEGIN CATCH
    SET @ErrNum = ERROR_NUMBER();
END CATCH;

SELECT @ActUtc = [LastWatermarkUtc], @ActKey = [LastSecondaryKey], @ActBatch = [LastReconciledBatchID]
FROM [ctl].[Watermark] WHERE [WatermarkID] = @WatermarkID;

IF @ErrNum = 53006 AND @ActUtc = '2026-06-01T10:00:01.000' AND @ActKey = 25 AND @ActBatch = @BatchOk4
    PRINT N'TEST 7 PASS: NULL secondary key on composite watermark rejected with 53006; watermark unchanged.';
ELSE
BEGIN
    PRINT N'TEST 7 FAIL: Expected error 53006 and unchanged watermark; got err=' + CAST(@ErrNum AS NVARCHAR(20));
    SET @Failures += 1;
END;

/* Clean up test fixture rows */
DELETE FROM [ctl].[DataQualityResult] WHERE [BatchID] = @BatchBadDq;
DELETE FROM [ctl].[Watermark] WHERE [WatermarkID] = @WatermarkID;
DELETE FROM [ctl].[BatchRun] WHERE [PipelineID] = @PipelineID;
DELETE FROM [ctl].[Pipeline] WHERE [PipelineID] = @PipelineID;

IF @Failures > 0
BEGIN
    DECLARE @FailSummary NVARCHAR(200) =
        N'007_control_watermark_tests FAILED with ' + CAST(@Failures AS NVARCHAR(20)) + N' failing test(s).';
    THROW 50060, @FailSummary, 1;
END;

PRINT N'=== ALL 7/7 WATERMARK REGRESSION TESTS PASSED ON DE_FOOD_CONTROL_TEST ===';
GO
