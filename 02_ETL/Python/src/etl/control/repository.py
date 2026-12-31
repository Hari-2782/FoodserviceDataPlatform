"""Parameterized SQL repository for DE_FOOD_CONTROL[_TEST] ctl.* tables and procedures."""

from __future__ import annotations

from contextlib import contextmanager
from datetime import datetime
from typing import Iterator
from uuid import UUID
import pyodbc

from ..db import drain_cursor
from ..exceptions import ConcurrencyLockError, FatalDbError
from ..models import (
    BatchMetrics,
    BatchRunRecord,
    DataQualityRecord,
    PipelineRecord,
    QuarantineRecord,
    TriggerSource,
    WatermarkState,
    WatermarkUpdate,
)


@contextmanager
def _managed_cursor(conn: pyodbc.Connection) -> Iterator[pyodbc.Cursor]:
    cur = conn.cursor()
    try:
        yield cur
    finally:
        try:
            cur.close()
        except Exception:
            pass


class ControlRepository:
    """Read/write operations against [ctl].* tables and [ctl].[usp_AdvanceWatermark]."""

    def acquire_applock(
        self,
        conn: pyodbc.Connection,
        *,
        resource_name: str,
        timeout_ms: int = 0,
    ) -> None:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @rc INT;
                EXEC @rc = sp_getapplock
                    @Resource = ?,
                    @LockMode = 'Exclusive',
                    @LockOwner = 'Session',
                    @LockTimeout = ?;
                SELECT @rc;
                """,
                resource_name,
                timeout_ms,
            )
            row = cur.fetchone()
            drain_cursor(cur)
        rc = int(row[0]) if row else -999
        if rc < 0:
            raise ConcurrencyLockError(
                f"Unable to acquire single-flight applock '{resource_name}' (sp_getapplock rc={rc}).",
                error_code=54000,
            )

    def release_applock(self, conn: pyodbc.Connection, *, resource_name: str) -> None:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @rc INT;
                EXEC @rc = sp_releaseapplock
                    @Resource = ?,
                    @LockOwner = 'Session';
                SELECT @rc;
                """,
                resource_name,
            )
            cur.fetchone()
            drain_cursor(cur)

    def get_pipeline(self, conn: pyodbc.Connection, pipeline_code: str) -> PipelineRecord:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                SELECT [PipelineID], [PipelineCode], [PipelineName], [TargetLayer],
                       [SourceDatabase], [TargetDatabase], [IsEnabled]
                FROM [ctl].[Pipeline]
                WHERE [PipelineCode] = ?;
                """,
                pipeline_code,
            )
            row = cur.fetchone()
            drain_cursor(cur)
        if row is None:
            raise FatalDbError(f"Pipeline '{pipeline_code}' not found in ctl.Pipeline.")
        return PipelineRecord(
            pipeline_id=int(row[0]),
            pipeline_code=str(row[1]),
            pipeline_name=str(row[2]),
            target_layer=str(row[3]),
            source_database=str(row[4]),
            target_database=str(row[5]),
            is_enabled=bool(row[6]),
        )

    def list_active_watermarks(
        self, conn: pyodbc.Connection, pipeline_id: int
    ) -> list[WatermarkState]:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                SELECT [WatermarkID], [PipelineID], [SourceDatabase], [SourceSchema], [SourceTable],
                       [ExtractionStrategy], [PrimaryWatermarkCol], [SecondaryKeyCol],
                       [LastWatermarkUtc], [LastSecondaryKey], [LookbackSeconds],
                       [LastReconciledBatchID], [IsActive]
                FROM [ctl].[Watermark]
                WHERE [PipelineID] = ? AND [IsActive] = 1
                ORDER BY [WatermarkID] ASC;
                """,
                pipeline_id,
            )
            rows = cur.fetchall()
            drain_cursor(cur)
        return [
            WatermarkState(
                watermark_id=int(r[0]),
                pipeline_id=int(r[1]),
                source_database=str(r[2]),
                source_schema=str(r[3]),
                source_table=str(r[4]),
                extraction_strategy=str(r[5]),
                primary_watermark_col=str(r[6]) if r[6] is not None else None,
                secondary_key_col=str(r[7]) if r[7] is not None else None,
                last_watermark_utc=r[8],
                last_secondary_key=int(r[9]) if r[9] is not None else None,
                lookback_seconds=int(r[10]),
                last_reconciled_batch_id=int(r[11]) if r[11] is not None else None,
                is_active=bool(r[12]),
            )
            for r in rows
        ]

    def find_running_batches(self, conn: pyodbc.Connection, pipeline_id: int) -> list[int]:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                SELECT [BatchID]
                FROM [ctl].[BatchRun]
                WHERE [PipelineID] = ? AND [Status] = 'Running'
                ORDER BY [BatchID] ASC;
                """,
                pipeline_id,
            )
            rows = [int(r[0]) for r in cur.fetchall()]
            drain_cursor(cur)
        return rows

    def create_batch_run(
        self,
        conn: pyodbc.Connection,
        *,
        pipeline_id: int,
        source_database: str,
        target_database: str,
        trigger_source: TriggerSource = "Manual",
        retry_of_batch_id: int | None = None,
    ) -> BatchRunRecord:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                INSERT INTO [ctl].[BatchRun]
                (
                    [PipelineID], [RetryOfBatchID], [SourceDatabase], [TargetDatabase],
                    [Status], [TriggerSource]
                )
                OUTPUT
                    INSERTED.[BatchID], INSERTED.[PipelineID], INSERTED.[RunGuid],
                    INSERTED.[RetryOfBatchID], INSERTED.[SourceDatabase], INSERTED.[TargetDatabase],
                    INSERTED.[Status], INSERTED.[TriggerSource], INSERTED.[StartedAtUtc],
                    INSERTED.[EndedAtUtc], INSERTED.[StagingRetainedUntilUtc]
                VALUES (?, ?, ?, ?, 'Running', ?);
                """,
                pipeline_id,
                retry_of_batch_id,
                source_database,
                target_database,
                trigger_source,
            )
            r = cur.fetchone()
            drain_cursor(cur)
        if r is None:
            raise FatalDbError("INSERT INTO ctl.BatchRun did not return a row.")
        return BatchRunRecord(
            batch_id=int(r[0]),
            pipeline_id=int(r[1]),
            run_guid=UUID(str(r[2])),
            retry_of_batch_id=int(r[3]) if r[3] is not None else None,
            source_database=str(r[4]),
            target_database=str(r[5]),
            status=str(r[6]),
            trigger_source=str(r[7]),
            started_at_utc=r[8],
            ended_at_utc=r[9],
            staging_retained_until_utc=r[10],
        )

    def get_batch_run(self, conn: pyodbc.Connection, batch_id: int) -> BatchRunRecord | None:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                SELECT [BatchID], [PipelineID], [RunGuid], [RetryOfBatchID],
                       [SourceDatabase], [TargetDatabase], [Status], [TriggerSource],
                       [StartedAtUtc], [EndedAtUtc], [StagingRetainedUntilUtc],
                       [RowsExtracted], [RowsStaged], [RowsInserted], [RowsUpdated], [RowsRejected],
                       [ErrorCode], [ErrorMessage]
                FROM [ctl].[BatchRun]
                WHERE [BatchID] = ?;
                """,
                batch_id,
            )
            r = cur.fetchone()
            drain_cursor(cur)
        if r is None:
            return None
        return BatchRunRecord(
            batch_id=int(r[0]),
            pipeline_id=int(r[1]),
            run_guid=UUID(str(r[2])),
            retry_of_batch_id=int(r[3]) if r[3] is not None else None,
            source_database=str(r[4]),
            target_database=str(r[5]),
            status=str(r[6]),
            trigger_source=str(r[7]),
            started_at_utc=r[8],
            ended_at_utc=r[9],
            staging_retained_until_utc=r[10],
            rows_extracted=int(r[11]),
            rows_staged=int(r[12]),
            rows_inserted=int(r[13]),
            rows_updated=int(r[14]),
            rows_rejected=int(r[15]),
            error_code=int(r[16]) if r[16] is not None else None,
            error_message=str(r[17]) if r[17] is not None else None,
        )

    def mark_batch_succeeded_in_txn(
        self,
        cur: pyodbc.Cursor,
        *,
        batch_id: int,
        metrics: BatchMetrics,
        retention_days: int,
    ) -> None:
        """Update BatchRun to Succeeded inside an active outer transaction (does not commit)."""
        cur.execute(
            """
            SET NOCOUNT ON;
            DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
            UPDATE [ctl].[BatchRun]
            SET
                [Status]                  = 'Succeeded',
                [EndedAtUtc]              = CASE WHEN @NowUtc >= [StartedAtUtc] THEN @NowUtc ELSE [StartedAtUtc] END,
                [StagingRetainedUntilUtc] = DATEADD(DAY, ?, CASE WHEN @NowUtc >= [StartedAtUtc] THEN @NowUtc ELSE [StartedAtUtc] END),
                [RowsExtracted]           = ?,
                [RowsStaged]              = ?,
                [RowsInserted]            = ?,
                [RowsUpdated]             = ?,
                [RowsRejected]            = ?,
                [ModifiedAtUtc]           = @NowUtc
            WHERE [BatchID] = ? AND [Status] = 'Running';
            SELECT @@ROWCOUNT;
            """,
            retention_days,
            metrics.rows_extracted,
            metrics.rows_staged,
            metrics.rows_inserted,
            metrics.rows_updated,
            metrics.rows_rejected,
            batch_id,
        )
        row = cur.fetchone()
        drain_cursor(cur)
        affected = int(row[0]) if row else 0
        if affected != 1:
            raise FatalDbError(
                f"Expected to transition exactly 1 Running BatchRun (BatchID={batch_id}) to Succeeded; affected={affected}."
            )

    def advance_watermark_in_txn(
        self,
        cur: pyodbc.Cursor,
        *,
        batch_id: int,
        update: WatermarkUpdate,
    ) -> dict:
        """Invoke ctl.usp_AdvanceWatermark inside the active outer transaction and drain result sets."""
        cur.execute(
            """
            EXEC [ctl].[usp_AdvanceWatermark]
                @WatermarkID     = ?,
                @BatchID         = ?,
                @NewWatermarkUtc = ?,
                @NewSecondaryKey = ?;
            """,
            update.watermark_id,
            batch_id,
            update.new_watermark_utc,
            update.new_secondary_key,
        )
        row = cur.fetchone()
        drain_cursor(cur)
        if row is None or str(row[5]) != "Advanced":
            raise FatalDbError(
                f"ctl.usp_AdvanceWatermark did not return AdvanceResult='Advanced' for WatermarkID={update.watermark_id}."
            )
        return {
            "watermark_id": int(row[0]),
            "strategy": str(row[1]),
            "last_watermark_utc": row[2],
            "last_secondary_key": int(row[3]) if row[3] is not None else None,
            "last_reconciled_batch_id": int(row[4]),
            "advance_result": str(row[5]),
        }

    def mark_batch_failed(
        self,
        conn: pyodbc.Connection,
        *,
        batch_id: int,
        error_code: int,
        error_message: str,
        metrics: BatchMetrics | None = None,
    ) -> None:
        m = metrics or BatchMetrics()
        trimmed_msg = error_message[:2000]
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                UPDATE [ctl].[BatchRun]
                SET
                    [Status]                  = 'Failed',
                    [EndedAtUtc]              = CASE WHEN @NowUtc >= [StartedAtUtc] THEN @NowUtc ELSE [StartedAtUtc] END,
                    [StagingRetainedUntilUtc] = NULL,
                    [RowsExtracted]           = CASE WHEN ? > [RowsExtracted] THEN ? ELSE [RowsExtracted] END,
                    [RowsStaged]              = CASE WHEN ? > [RowsStaged] THEN ? ELSE [RowsStaged] END,
                    [RowsInserted]            = CASE WHEN ? > [RowsInserted] THEN ? ELSE [RowsInserted] END,
                    [RowsUpdated]             = CASE WHEN ? > [RowsUpdated] THEN ? ELSE [RowsUpdated] END,
                    [RowsRejected]            = CASE WHEN ? > [RowsRejected] THEN ? ELSE [RowsRejected] END,
                    [ErrorCode]               = ?,
                    [ErrorMessage]            = ?,
                    [ModifiedAtUtc]           = @NowUtc
                WHERE [BatchID] = ? AND [Status] = 'Running';
                """,
                m.rows_extracted, m.rows_extracted,
                m.rows_staged, m.rows_staged,
                m.rows_inserted, m.rows_inserted,
                m.rows_updated, m.rows_updated,
                m.rows_rejected, m.rows_rejected,
                error_code,
                trimmed_msg,
                batch_id,
            )
            drain_cursor(cur)

    def mark_batch_cancelled(
        self,
        conn: pyodbc.Connection,
        *,
        batch_id: int,
        reason: str,
    ) -> None:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                UPDATE [ctl].[BatchRun]
                SET
                    [Status]                  = 'Cancelled',
                    [EndedAtUtc]              = CASE WHEN @NowUtc >= [StartedAtUtc] THEN @NowUtc ELSE [StartedAtUtc] END,
                    [StagingRetainedUntilUtc] = NULL,
                    [ErrorMessage]            = ?,
                    [ModifiedAtUtc]           = @NowUtc
                WHERE [BatchID] = ? AND [Status] = 'Running';
                """,
                reason[:2000],
                batch_id,
            )
            drain_cursor(cur)

    def record_dq_result(self, conn: pyodbc.Connection, record: DataQualityRecord) -> int:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                INSERT INTO [ctl].[DataQualityResult]
                (
                    [BatchID], [RuleCode], [RuleName], [TargetObject], [Severity],
                    [ExpectedValue], [ActualValue], [DiscrepancyPct], [Passed], [Details]
                )
                OUTPUT INSERTED.[ResultID]
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                record.batch_id,
                record.rule_code,
                record.rule_name,
                record.target_object,
                record.severity,
                record.expected_value,
                record.actual_value,
                record.discrepancy_pct,
                1 if record.passed else 0,
                record.details,
            )
            row = cur.fetchone()
            drain_cursor(cur)
        return int(row[0])

    def record_quarantine(self, conn: pyodbc.Connection, record: QuarantineRecord) -> int:
        with _managed_cursor(conn) as cur:
            cur.execute(
                """
                INSERT INTO [ctl].[RejectQuarantine]
                (
                    [BatchID], [SourceTable], [BusinessKey], [IssueType], [Severity],
                    [Reason], [PayloadFormat], [PayloadJson], [RawPayload], [PayloadUri]
                )
                OUTPUT INSERTED.[QuarantineID]
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                record.batch_id,
                record.source_table,
                record.business_key,
                record.issue_type,
                record.severity,
                record.reason,
                record.payload_format,
                record.payload_json,
                record.raw_payload,
                record.payload_uri,
            )
            row = cur.fetchone()
            drain_cursor(cur)
        return int(row[0])
