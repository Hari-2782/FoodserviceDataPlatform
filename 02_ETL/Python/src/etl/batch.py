"""Batch lifecycle management and atomic Control DB watermark finalisation."""

from __future__ import annotations

from typing import Callable
import pyodbc

from .config import EtlSettings
from .control.repository import ControlRepository
from .db import DatabaseConnectionManager
from .exceptions import ConcurrencyLockError, ConfigurationError, FinalisationError
from .logging_config import CorrelatedLogger
from .models import (
    BatchMetrics,
    BatchRunRecord,
    FinalisationOutcome,
    PipelineRecord,
    TriggerSource,
    WatermarkState,
    WatermarkUpdate,
)
from .retry import extract_sql_error_code, run_with_retry


class BatchLifecycleManager:
    """Coordinates single-flight applocks, BatchRun creation, failure persistence, and atomic finalisation."""

    def __init__(
        self,
        settings: EtlSettings,
        db_manager: DatabaseConnectionManager,
        repo: ControlRepository,
        logger: CorrelatedLogger,
    ) -> None:
        self.settings = settings
        self.db_manager = db_manager
        self.repo = repo
        self.logger = logger

    @property
    def applock_resource(self) -> str:
        return f"{self.settings.pipeline.pipeline_code}_{self.settings.env}"

    def open_batch(
        self,
        lock_conn: pyodbc.Connection,
        *,
        trigger_source: TriggerSource = "Manual",
        retry_of_batch_id: int | None = None,
        abandon_stale: bool = False,
    ) -> tuple[PipelineRecord, BatchRunRecord, list[WatermarkState]]:
        """Acquire single-flight lock, verify no stale Running batch, and insert BatchRun."""
        if not getattr(lock_conn, "autocommit", False):
            raise ConfigurationError(
                "open_batch() requires lock_conn with autocommit=True so BatchRun DML commits "
                "immediately without holding row locks across the batch lifecycle."
            )
        self.repo.acquire_applock(lock_conn, resource_name=self.applock_resource, timeout_ms=0)
        try:
            pipeline = self.repo.get_pipeline(lock_conn, self.settings.pipeline.pipeline_code)
            if not pipeline.is_enabled:
                raise ConcurrencyLockError(
                    f"Pipeline '{pipeline.pipeline_code}' is disabled in ctl.Pipeline."
                )

            stale_ids = self.repo.find_running_batches(lock_conn, pipeline.pipeline_id)
            if stale_ids:
                if not abandon_stale:
                    raise ConcurrencyLockError(
                        f"Stale Running batch(es) found for pipeline '{pipeline.pipeline_code}': {stale_ids}. "
                        "Inspect and resolve or pass abandon_stale=True."
                    )
                for stale_id in stale_ids:
                    self.repo.mark_batch_failed(
                        lock_conn,
                        batch_id=stale_id,
                        error_code=54001,
                        error_message="Marked Failed as stale Running batch before starting new run.",
                    )
                    self.logger.warning("Abandoned stale Running batch.", stale_batch_id=stale_id)

            batch = self.repo.create_batch_run(
                lock_conn,
                pipeline_id=pipeline.pipeline_id,
                source_database=self.settings.databases.source_database,
                target_database=self.settings.databases.dw_database,
                trigger_source=trigger_source,
                retry_of_batch_id=retry_of_batch_id,
            )
            watermarks = self.repo.list_active_watermarks(lock_conn, pipeline.pipeline_id)
            self.logger.info(
                "Opened ETL BatchRun.",
                step="INIT",
                batch_id=batch.batch_id,
                run_guid=str(batch.run_guid),
                started_at_utc=batch.started_at_utc.isoformat(),
                active_watermarks=len(watermarks),
            )
            return pipeline, batch, watermarks
        except Exception:
            try:
                self.repo.release_applock(lock_conn, resource_name=self.applock_resource)
            except Exception:
                pass
            raise

    def release_lock(self, lock_conn: pyodbc.Connection) -> None:
        try:
            self.repo.release_applock(lock_conn, resource_name=self.applock_resource)
        except Exception as exc:
            self.logger.warning("Failed to release applock cleanly.", error=str(exc))

    def fail_batch(
        self,
        *,
        batch_id: int,
        error_code: int,
        error_message: str,
        metrics: BatchMetrics | None = None,
    ) -> None:
        """Persist BatchRun.Status='Failed' on a fresh autocommit Control DB connection."""
        with self.db_manager.connect("control", allow_write=True, autocommit=True) as conn:
            self.repo.mark_batch_failed(
                conn,
                batch_id=batch_id,
                error_code=error_code,
                error_message=error_message,
                metrics=metrics,
            )

    def finalise_batch_atomically(
        self,
        *,
        batch: BatchRunRecord,
        metrics: BatchMetrics,
        watermark_updates: list[WatermarkUpdate],
        pre_commit_hook: Callable[[], None] | None = None,
        commit_fn: Callable[[pyodbc.Connection], None] | None = None,
    ) -> FinalisationOutcome:
        """Atomically mark BatchRun='Succeeded' and advance all watermarks in ONE Control transaction.

        Safeguards:
          1. Explicit rollback of the outer transaction on any SQL or Python exception.
          2. Only AFTER rollback, persist BatchRun.Status='Failed' on a fresh autocommit connection.
          3. Drain all SQL result sets on every step before committing.
          4. If commit() raises (ambiguous ACK loss), DO NOT blindly retry: reconnect and inspect
             persisted BatchRun.Status + all target watermarks to verify commit vs. rollback.
        """
        if not watermark_updates:
            raise ConfigurationError(
                f"finalise_batch_atomically() requires at least one WatermarkUpdate for BatchID={batch.batch_id}."
            )
        ordered_updates = sorted(watermark_updates, key=lambda u: u.watermark_id)
        target_wm_ids = {u.watermark_id for u in ordered_updates}
        if len(target_wm_ids) != len(ordered_updates):
            raise ConfigurationError(
                f"Duplicate watermark_id detected in watermark_updates for BatchID={batch.batch_id}."
            )
        do_commit = commit_fn or (lambda c: c.commit())

        pre_commit_error: tuple[int, BaseException] | None = None
        commit_error: BaseException | None = None

        with self.db_manager.connect("control", allow_write=True, autocommit=False) as txn_conn:
            cur = txn_conn.cursor()
            try:
                self.repo.mark_batch_succeeded_in_txn(
                    cur,
                    batch_id=batch.batch_id,
                    metrics=metrics,
                    retention_days=self.settings.pipeline.staging_retention_days,
                )
                for upd in ordered_updates:
                    self.repo.advance_watermark_in_txn(
                        cur, batch_id=batch.batch_id, update=upd
                    )
                if pre_commit_hook is not None:
                    pre_commit_hook()
            except Exception as exc:
                # Safeguard 1: Explicit rollback of outer transaction first
                try:
                    txn_conn.rollback()
                except Exception:
                    pass
                err_code = extract_sql_error_code(exc) or getattr(exc, "error_code", None) or 54010
                pre_commit_error = (err_code, exc)
            finally:
                try:
                    cur.close()
                except Exception:
                    pass

            if pre_commit_error is None:
                # Attempt atomic commit of BatchRun='Succeeded' + all watermark advances
                try:
                    do_commit(txn_conn)
                except Exception as exc:
                    commit_error = exc
                    try:
                        txn_conn.rollback()
                    except Exception:
                        pass

        # Safeguard 2: Only AFTER txn_conn has rolled back AND closed, persist Failed on fresh connection
        if pre_commit_error is not None:
            err_code, exc = pre_commit_error
            self.fail_batch(
                batch_id=batch.batch_id,
                error_code=err_code,
                error_message=f"Atomic finalisation rolled back: {exc}",
                metrics=metrics,
            )
            self.logger.error(
                "Atomic finalisation failed and rolled back cleanly; batch marked Failed.",
                step="FINALISE",
                batch_id=batch.batch_id,
                error_code=err_code,
                error=str(exc),
            )
            raise FinalisationError(
                f"Atomic finalisation rolled back for BatchID={batch.batch_id}: {exc}",
                error_code=err_code,
            ) from exc

        if commit_error is None:
            self.logger.info(
                "Atomic finalisation committed BatchRun=Succeeded and all watermarks.",
                step="FINALISE",
                batch_id=batch.batch_id,
                watermarks_advanced=len(ordered_updates),
            )
            return FinalisationOutcome(
                batch_id=batch.batch_id,
                status="Succeeded",
                watermarks_advanced=len(ordered_updates),
                commit_verified_after_disconnect=False,
            )

        # Safeguard 4 & 5: Ambiguous commit — reconnect and inspect persisted state; NEVER blindly retry
        return self._reconcile_ambiguous_commit(
            batch=batch,
            metrics=metrics,
            target_wm_ids=target_wm_ids,
            commit_error=commit_error,
        )

    def _reconcile_ambiguous_commit(
        self,
        *,
        batch: BatchRunRecord,
        metrics: BatchMetrics,
        target_wm_ids: set[int],
        commit_error: BaseException,
    ) -> FinalisationOutcome:
        def _probe_persisted_state() -> tuple[BatchRunRecord | None, list[WatermarkState]]:
            with self.db_manager.connect("control", allow_write=False, autocommit=True) as probe_conn:
                persisted_batch = self.repo.get_batch_run(probe_conn, batch.batch_id)
                active_wms = self.repo.list_active_watermarks(probe_conn, batch.pipeline_id)
                return persisted_batch, active_wms

        persisted, wms = run_with_retry(
            _probe_persisted_state,
            self.settings.pipeline.retry,
            operation_name="FINALISE_RECONCILE_PROBE",
            logger=self.logger,
        )

        advanced_ids = {
            w.watermark_id
            for w in wms
            if w.watermark_id in target_wm_ids and w.last_reconciled_batch_id == batch.batch_id
        }

        if persisted is not None and persisted.status == "Succeeded" and advanced_ids == target_wm_ids:
            self.logger.warning(
                "Commit ACK failed, but reconnection confirmed BatchRun=Succeeded and all watermarks committed.",
                step="FINALISE",
                batch_id=batch.batch_id,
                watermarks_advanced=len(advanced_ids),
                commit_error=str(commit_error),
            )
            return FinalisationOutcome(
                batch_id=batch.batch_id,
                status="Succeeded",
                watermarks_advanced=len(advanced_ids),
                commit_verified_after_disconnect=True,
            )

        if persisted is not None and persisted.status == "Running" and len(advanced_ids) == 0:
            self.fail_batch(
                batch_id=batch.batch_id,
                error_code=54002,
                error_message=f"Commit failed and verified rolled back (0 watermarks advanced): {commit_error}",
                metrics=metrics,
            )
            self.logger.error(
                "Commit failed and reconnection confirmed full rollback (0 watermarks advanced); batch marked Failed.",
                step="FINALISE",
                batch_id=batch.batch_id,
                commit_error=str(commit_error),
            )
            raise FinalisationError(
                f"Commit failed for BatchID={batch.batch_id}; verified rolled back and marked Failed: {commit_error}",
                error_code=54002,
            ) from commit_error

        # Impossible under atomic SQL Server commit, but fail loudly if ever observed
        raise FinalisationError(
            f"AMBIGUOUS PARTIAL STATE after commit error on BatchID={batch.batch_id}: "
            f"persisted_status={persisted.status if persisted else None}, "
            f"advanced={len(advanced_ids)}/{len(target_wm_ids)}: {commit_error}",
            error_code=54099,
        ) from commit_error
