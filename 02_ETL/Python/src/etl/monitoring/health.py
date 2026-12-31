"""Read-only ETL operational health metrics collector and threshold evaluator.

Exit code convention:
  - HEALTHY  -> 0
  - WARNING  -> 1
  - CRITICAL -> 2
"""

from __future__ import annotations

from datetime import datetime, timezone
from decimal import Decimal
from typing import Literal
from pydantic import BaseModel, Field

from ..config import EtlSettings
from ..db import DatabaseConnectionManager, drain_cursor
from ..reconcile import DeliveryOtifReport, compute_otif_report

HealthStatus = Literal["HEALTHY", "WARNING", "CRITICAL"]


class HealthThresholds(BaseModel):
    stale_running_minutes: int = Field(default=60, ge=0)
    warning_watermark_lag_hours: float = Field(default=26.0, gt=0.0)
    critical_watermark_lag_hours: float = Field(default=48.0, gt=0.0)
    critical_consecutive_failures: int = Field(default=2, ge=1)
    warning_unknown_otif_pct: float = Field(default=20.0, ge=0.0, le=100.0)
    critical_unknown_otif_pct: float = Field(default=30.0, ge=0.0, le=100.0)


class LastBatchSummary(BaseModel):
    batch_id: int
    status: str
    started_at_utc: datetime
    ended_at_utc: datetime | None = None
    duration_seconds: float | None = None
    rows_extracted: int = 0
    rows_staged: int = 0
    rows_inserted: int = 0
    rows_updated: int = 0
    rows_rejected: int = 0
    error_code: int | None = None
    error_message: str | None = None


class HealthReport(BaseModel):
    env: str
    pipeline_code: str
    checked_at_utc: datetime
    status: HealthStatus
    exit_code: int
    reasons: list[str] = Field(default_factory=list)
    last_batch: LastBatchSummary | None = None
    last_success: LastBatchSummary | None = None
    failed_batches_24h: int = 0
    consecutive_failures: int = 0
    stale_running_batch_ids: list[int] = Field(default_factory=list)
    active_watermarks: int = 0
    uninitialized_watermarks: int = 0
    max_watermark_lag_hours: float | None = None
    dq_failures_last_batch: int = 0
    quarantine_rows_last_batch: int = 0
    otif_report: DeliveryOtifReport | None = None


def evaluate_health_status(
    *,
    last_batch: LastBatchSummary | None,
    last_success: LastBatchSummary | None,
    consecutive_failures: int,
    stale_running_batch_ids: list[int],
    uninitialized_watermarks: int,
    max_watermark_lag_hours: float | None,
    dq_failures_last_batch: int,
    quarantine_rows_last_batch: int,
    otif_report: DeliveryOtifReport | None,
    thresholds: HealthThresholds,
) -> tuple[HealthStatus, int, list[str]]:
    """Pure, deterministic Healthy (0) / Warning (1) / Critical (2) classifier."""
    critical_reasons: list[str] = []
    warning_reasons: list[str] = []

    if stale_running_batch_ids:
        critical_reasons.append(
            f"Stale Running batch(es) exceeding {thresholds.stale_running_minutes}m: {stale_running_batch_ids}"
        )

    if consecutive_failures >= thresholds.critical_consecutive_failures:
        critical_reasons.append(
            f"Consecutive failed batches ({consecutive_failures}) >= critical threshold ({thresholds.critical_consecutive_failures})."
        )
    elif last_batch is not None and last_batch.status == "Failed":
        warning_reasons.append(
            f"Latest batch (BatchID={last_batch.batch_id}) Failed (error_code={last_batch.error_code})."
        )

    if max_watermark_lag_hours is not None:
        if max_watermark_lag_hours > thresholds.critical_watermark_lag_hours:
            critical_reasons.append(
                f"Watermark lag ({max_watermark_lag_hours:.2f}h) > critical threshold ({thresholds.critical_watermark_lag_hours}h)."
            )
        elif max_watermark_lag_hours > thresholds.warning_watermark_lag_hours:
            warning_reasons.append(
                f"Watermark lag ({max_watermark_lag_hours:.2f}h) > warning threshold ({thresholds.warning_watermark_lag_hours}h)."
            )

    if last_success is None:
        if last_batch is not None and last_batch.status == "Failed":
            critical_reasons.append("No successful batch recorded and latest batch Failed.")
        else:
            warning_reasons.append("No successful batch recorded yet (initial baseline load pending).")
    elif uninitialized_watermarks > 0:
        warning_reasons.append(f"{uninitialized_watermarks} active watermark(s) have not been reconciled yet.")

    if dq_failures_last_batch > 0:
        if last_batch is not None and last_batch.status == "Failed":
            warning_reasons.append(f"{dq_failures_last_batch} DQ/reconciliation check(s) failed in latest batch.")
        else:
            warning_reasons.append(f"{dq_failures_last_batch} non-blocking DQ warning(s) recorded in latest batch.")

    if quarantine_rows_last_batch > 0:
        warning_reasons.append(f"{quarantine_rows_last_batch} row(s) quarantined in latest batch.")

    if otif_report is not None and otif_report.total_lines > 0:
        unk_pct = float(otif_report.unknown_otif_pct)
        if unk_pct > thresholds.critical_unknown_otif_pct:
            critical_reasons.append(
                f"UnknownOTIFPct ({unk_pct:.2f}%) > critical threshold ({thresholds.critical_unknown_otif_pct}%)."
            )
        elif unk_pct > thresholds.warning_unknown_otif_pct:
            warning_reasons.append(
                f"UnknownOTIFPct ({unk_pct:.2f}%) > warning threshold ({thresholds.warning_unknown_otif_pct}%)."
            )

    if critical_reasons:
        return "CRITICAL", 2, critical_reasons + warning_reasons
    if warning_reasons:
        return "WARNING", 1, warning_reasons
    return "HEALTHY", 0, ["All ETL health, watermark lag, DQ, and OTIF checks within healthy thresholds."]


def _row_to_batch_summary(r) -> LastBatchSummary:
    started: datetime = r[2]
    ended: datetime | None = r[3]
    duration = (ended - started).total_seconds() if ended is not None else None
    return LastBatchSummary(
        batch_id=int(r[0]),
        status=str(r[1]),
        started_at_utc=started,
        ended_at_utc=ended,
        duration_seconds=round(duration, 3) if duration is not None else None,
        rows_extracted=int(r[4]),
        rows_staged=int(r[5]),
        rows_inserted=int(r[6]),
        rows_updated=int(r[7]),
        rows_rejected=int(r[8]),
        error_code=int(r[9]) if r[9] is not None else None,
        error_message=str(r[10]) if r[10] is not None else None,
    )


class HealthEvaluator:
    """Strictly read-only health inspector querying DE_FOOD_CONTROL[_TEST] and DE_FOOD_DW[_TEST]."""

    def __init__(
        self,
        settings: EtlSettings,
        db_manager: DatabaseConnectionManager,
        *,
        thresholds: HealthThresholds | None = None,
    ) -> None:
        self.settings = settings
        self.db_manager = db_manager
        self.thresholds = thresholds or HealthThresholds()

    def collect(self, *, as_of_utc: datetime | None = None) -> HealthReport:
        now_utc = (as_of_utc or datetime.now(timezone.utc)).replace(tzinfo=None)
        pipeline_code = self.settings.pipeline.pipeline_code

        with self.db_manager.connect("control", allow_write=False, autocommit=True) as ctl_conn:
            cur = ctl_conn.cursor()
            try:
                cur.execute(
                    "SELECT [PipelineID] FROM [ctl].[Pipeline] WHERE [PipelineCode] = ?;",
                    pipeline_code,
                )
                p_row = cur.fetchone()
                drain_cursor(cur)
                if p_row is None:
                    return HealthReport(
                        env=self.settings.env,
                        pipeline_code=pipeline_code,
                        checked_at_utc=now_utc,
                        status="CRITICAL",
                        exit_code=2,
                        reasons=[f"Pipeline '{pipeline_code}' not found in ctl.Pipeline."],
                    )
                pipeline_id = int(p_row[0])

                # Recent batches (top 20) for last_batch, consecutive_failures, failed_24h
                cur.execute(
                    """
                    SELECT TOP 20
                        [BatchID], [Status], [StartedAtUtc], [EndedAtUtc],
                        [RowsExtracted], [RowsStaged], [RowsInserted], [RowsUpdated], [RowsRejected],
                        [ErrorCode], [ErrorMessage]
                    FROM [ctl].[BatchRun]
                    WHERE [PipelineID] = ?
                    ORDER BY [BatchID] DESC;
                    """,
                    pipeline_id,
                )
                recent_rows = cur.fetchall()
                drain_cursor(cur)

                last_batch = _row_to_batch_summary(recent_rows[0]) if recent_rows else None
                consecutive_failures = 0
                for r in recent_rows:
                    if str(r[1]) == "Failed":
                        consecutive_failures += 1
                    else:
                        break

                # Last succeeded batch
                cur.execute(
                    """
                    SELECT TOP 1
                        [BatchID], [Status], [StartedAtUtc], [EndedAtUtc],
                        [RowsExtracted], [RowsStaged], [RowsInserted], [RowsUpdated], [RowsRejected],
                        [ErrorCode], [ErrorMessage]
                    FROM [ctl].[BatchRun]
                    WHERE [PipelineID] = ? AND [Status] = 'Succeeded'
                    ORDER BY [BatchID] DESC;
                    """,
                    pipeline_id,
                )
                succ_row = cur.fetchone()
                drain_cursor(cur)
                last_success = _row_to_batch_summary(succ_row) if succ_row else None

                # Failed batches in last 24 hours
                cur.execute(
                    """
                    SELECT COUNT(*)
                    FROM [ctl].[BatchRun]
                    WHERE [PipelineID] = ?
                      AND [Status] = 'Failed'
                      AND [StartedAtUtc] >= DATEADD(HOUR, -24, ?);
                    """,
                    pipeline_id,
                    now_utc,
                )
                failed_24h = int(cur.fetchone()[0])
                drain_cursor(cur)

                # Stale Running batches
                cur.execute(
                    """
                    SELECT [BatchID]
                    FROM [ctl].[BatchRun]
                    WHERE [PipelineID] = ?
                      AND [Status] = 'Running'
                      AND DATEDIFF(MINUTE, [StartedAtUtc], ?) >= ?
                    ORDER BY [BatchID] ASC;
                    """,
                    pipeline_id,
                    now_utc,
                    self.thresholds.stale_running_minutes,
                )
                stale_ids = [int(r[0]) for r in cur.fetchall()]
                drain_cursor(cur)

                # Active watermark lag
                cur.execute(
                    """
                    SELECT [LastReconciledBatchID], [ModifiedAtUtc]
                    FROM [ctl].[Watermark]
                    WHERE [PipelineID] = ? AND [IsActive] = 1;
                    """,
                    pipeline_id,
                )
                wm_rows = cur.fetchall()
                drain_cursor(cur)
                active_wms = len(wm_rows)
                uninit_wms = sum(1 for r in wm_rows if r[0] is None)
                reconciled_ts = [r[1] for r in wm_rows if r[0] is not None and r[1] is not None]
                max_lag_hours: float | None = None
                if reconciled_ts:
                    oldest_reconciled = min(reconciled_ts)
                    max_lag_hours = round(max(0.0, (now_utc - oldest_reconciled).total_seconds() / 3600.0), 3)

                # DQ failures & quarantine counts for latest batch
                dq_fails = 0
                quar_cnt = 0
                if last_batch is not None:
                    cur.execute(
                        "SELECT COUNT(*) FROM [ctl].[DataQualityResult] WHERE [BatchID] = ? AND [Passed] = 0;",
                        last_batch.batch_id,
                    )
                    dq_fails = int(cur.fetchone()[0])
                    drain_cursor(cur)

                    cur.execute(
                        "SELECT COUNT(*) FROM [ctl].[RejectQuarantine] WHERE [BatchID] = ?;",
                        last_batch.batch_id,
                    )
                    quar_cnt = int(cur.fetchone()[0])
                    drain_cursor(cur)
            finally:
                try:
                    cur.close()
                except Exception:
                    pass

        # Read-only FactDelivery OTIF unknown-outcome query against DW
        otif_report: DeliveryOtifReport | None = None
        with self.db_manager.connect("dw", allow_write=False, autocommit=True) as dw_conn:
            dcur = dw_conn.cursor()
            try:
                dcur.execute(
                    """
                    SELECT
                        COUNT(*),
                        SUM(CASE WHEN DeliveryStatus = 'Cancelled' OR IsDeliveryDeleted = 1 OR IsLineDeleted = 1 THEN 1 ELSE 0 END),
                        SUM(CASE WHEN IsOTIF IS NOT NULL THEN 1 ELSE 0 END),
                        SUM(CASE WHEN IsOTIF = 1 THEN 1 ELSE 0 END),
                        SUM(CASE WHEN IsOTIF IS NULL AND DeliveryStatus NOT IN ('Cancelled','Planned','Picking','Dispatched','InTransit')
                                  AND IsDeliveryDeleted = 0 AND IsLineDeleted = 0 THEN 1 ELSE 0 END)
                    FROM [dw].[FactDelivery];
                    """
                )
                r = dcur.fetchone()
                drain_cursor(dcur)
                if r is not None and int(r[0] or 0) > 0:
                    otif_report = compute_otif_report(
                        total_lines=int(r[0] or 0),
                        cancelled_lines=int(r[1] or 0),
                        known_otif_lines=int(r[2] or 0),
                        known_otif_passed=int(r[3] or 0),
                        unknown_otif_line_count=int(r[4] or 0),
                    )
            finally:
                try:
                    dcur.close()
                except Exception:
                    pass

        status, exit_code, reasons = evaluate_health_status(
            last_batch=last_batch,
            last_success=last_success,
            consecutive_failures=consecutive_failures,
            stale_running_batch_ids=stale_ids,
            uninitialized_watermarks=uninit_wms,
            max_watermark_lag_hours=max_lag_hours,
            dq_failures_last_batch=dq_fails,
            quarantine_rows_last_batch=quar_cnt,
            otif_report=otif_report,
            thresholds=self.thresholds,
        )

        return HealthReport(
            env=self.settings.env,
            pipeline_code=pipeline_code,
            checked_at_utc=now_utc,
            status=status,
            exit_code=exit_code,
            reasons=reasons,
            last_batch=last_batch,
            last_success=last_success,
            failed_batches_24h=failed_24h,
            consecutive_failures=consecutive_failures,
            stale_running_batch_ids=stale_ids,
            active_watermarks=active_wms,
            uninitialized_watermarks=uninit_wms,
            max_watermark_lag_hours=max_lag_hours,
            dq_failures_last_batch=dq_fails,
            quarantine_rows_last_batch=quar_cnt,
            otif_report=otif_report,
        )
