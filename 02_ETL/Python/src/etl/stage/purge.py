"""Controlled 7-day staging retention & BatchID-scoped purge (never TRUNCATE, never purge Failed/Running)."""

from __future__ import annotations

from datetime import datetime, timezone
from pydantic import BaseModel, Field

from ..config import EtlSettings
from ..db import DatabaseConnectionManager, drain_cursor
from ..extract.specs import ALL_STAGING_TARGETS
from ..logging_config import CorrelatedLogger


class PurgeCandidateBatch(BaseModel):
    batch_id: int
    status: str
    staging_retained_until_utc: datetime
    table_counts: dict[str, int] = Field(default_factory=dict)
    total_rows: int = 0


class PurgeSummary(BaseModel):
    as_of_utc: datetime
    dry_run: bool
    eligible_batches: list[PurgeCandidateBatch] = Field(default_factory=list)
    total_rows_candidate: int = 0
    total_rows_deleted: int = 0


def is_batch_purge_eligible(
    *,
    status: str,
    staging_retained_until_utc: datetime | None,
    as_of_utc: datetime,
) -> bool:
    """Pure eligibility rule: strictly Succeeded batches whose 7-day retention window has elapsed."""
    if status != "Succeeded" or staging_retained_until_utc is None:
        return False
    ret_naive = staging_retained_until_utc.replace(tzinfo=None)
    as_of_naive = as_of_utc.replace(tzinfo=None)
    return ret_naive <= as_of_naive


class StagingPurgeManager:
    """Audited, transaction-safe, BatchID-scoped staging purge."""

    def __init__(
        self,
        settings: EtlSettings,
        db_manager: DatabaseConnectionManager,
        logger: CorrelatedLogger,
    ) -> None:
        self.settings = settings
        self.db_manager = db_manager
        self.logger = logger

    def purge_expired_staging(
        self,
        *,
        as_of_utc: datetime | None = None,
        dry_run: bool = True,
    ) -> PurgeSummary:
        effective_as_of = (as_of_utc or datetime.now(timezone.utc)).replace(tzinfo=None)
        summary = PurgeSummary(as_of_utc=effective_as_of, dry_run=dry_run)

        with self.db_manager.connect("control", allow_write=False, autocommit=True) as ctl_conn:
            ccur = ctl_conn.cursor()
            try:
                ccur.execute(
                    """
                    SELECT [BatchID], [Status], [StagingRetainedUntilUtc]
                    FROM [ctl].[BatchRun]
                    WHERE [Status] = 'Succeeded'
                      AND [StagingRetainedUntilUtc] IS NOT NULL
                      AND [StagingRetainedUntilUtc] <= ?
                    ORDER BY [BatchID] ASC;
                    """,
                    effective_as_of,
                )
                eligible_rows = ccur.fetchall()
                drain_cursor(ccur)
            finally:
                try:
                    ccur.close()
                except Exception:
                    pass

        if not eligible_rows:
            self.logger.info("Staging purge found 0 eligible expired Succeeded batches.", step="PURGE", dry_run=dry_run)
            return summary

        with self.db_manager.connect("dw", allow_write=not dry_run, autocommit=False) as dw_conn:
            for row in eligible_rows:
                batch_id = int(row[0])
                status = str(row[1])
                retained_until: datetime = row[2]
                if not is_batch_purge_eligible(
                    status=status, staging_retained_until_utc=retained_until, as_of_utc=effective_as_of
                ):
                    continue

                table_counts: dict[str, int] = {}
                cur = dw_conn.cursor()
                try:
                    for spec in ALL_STAGING_TARGETS:
                        cur.execute(
                            f"SELECT COUNT(*) FROM {spec.staging_table} WHERE [BatchID] = ?;",
                            batch_id,
                        )
                        cnt = int(cur.fetchone()[0])
                        drain_cursor(cur)
                        if cnt > 0:
                            table_counts[spec.staging_table] = cnt

                    total_for_batch = sum(table_counts.values())
                    candidate = PurgeCandidateBatch(
                        batch_id=batch_id,
                        status=status,
                        staging_retained_until_utc=retained_until,
                        table_counts=table_counts,
                        total_rows=total_for_batch,
                    )
                    summary.eligible_batches.append(candidate)
                    summary.total_rows_candidate += total_for_batch

                    if not dry_run and total_for_batch > 0:
                        deleted_for_batch = 0
                        for stg_tbl in table_counts:
                            cur.execute(f"DELETE FROM {stg_tbl} WHERE [BatchID] = ?;", batch_id)
                            deleted_for_batch += max(0, cur.rowcount)
                            drain_cursor(cur)
                        dw_conn.commit()
                        summary.total_rows_deleted += deleted_for_batch
                        self.logger.info(
                            "Purged expired Succeeded staging batch.",
                            step="PURGE",
                            purged_batch_id=batch_id,
                            rows_deleted=deleted_for_batch,
                            table_counts=table_counts,
                        )
                except Exception:
                    try:
                        dw_conn.rollback()
                    except Exception:
                        pass
                    raise
                finally:
                    try:
                        cur.close()
                    except Exception:
                        pass

        return summary
