"""End-to-end Phase 8B ETL Orchestrator: Source -> Extract -> Stage -> DQ -> Dims -> Facts -> Reconcile -> Finalise."""

from __future__ import annotations

import inspect
from typing import Any, Callable
from pydantic import BaseModel

from .batch import BatchLifecycleManager
from .config import EtlSettings
from .control.repository import ControlRepository
from .db import DatabaseConnectionManager
from .dimensions.loader import DimensionLoadSummary, DimensionPipeline
from .dq.validator import DqSummary, StagingDqValidator
from .exceptions import ConfigurationError, DataQualityError
from .facts.loader import FactLoadSummary, FactPipeline
from .logging_config import CorrelatedLogger
from .models import BatchMetrics, FinalisationOutcome, TriggerSource
from .monitoring.alerts import AlertDispatcher, build_alert_from_etl_failure, safe_dispatch_alert
from .reconcile import ReconciliationEngine, ReconciliationSummary
from .retry import extract_sql_error_code
from .stage.loader import ExtractionSummary, StagingPipeline
from .stage.purge import PurgeSummary, StagingPurgeManager


class PipelineRunResult(BaseModel):
    batch_id: int | None = None
    status: str
    dry_run: bool = False
    extraction: ExtractionSummary | None = None
    dq: DqSummary | None = None
    dimensions: DimensionLoadSummary | None = None
    facts: FactLoadSummary | None = None
    reconciliation: ReconciliationSummary | None = None
    finalisation: FinalisationOutcome | None = None


class EtlOrchestrator:
    """Single authoritative orchestrator composing all Phase 8B.2-8B.6 components."""

    def __init__(
        self,
        settings: EtlSettings,
        db_manager: DatabaseConnectionManager,
        logger: CorrelatedLogger,
        *,
        alert_dispatcher: AlertDispatcher | None = None,
    ) -> None:
        self.settings = settings
        self.db_manager = db_manager
        self.logger = logger
        self.alert_dispatcher = alert_dispatcher
        self.repo = ControlRepository()
        self.lifecycle = BatchLifecycleManager(settings, db_manager, self.repo, logger)
        self.staging = StagingPipeline(settings, db_manager, logger)
        self.dq = StagingDqValidator(settings, self.repo, logger)
        self.dimensions = DimensionPipeline(settings, db_manager, logger)
        self.facts = FactPipeline(settings, db_manager, self.repo, logger)
        self.reconciler = ReconciliationEngine(settings, db_manager, self.repo, logger)
        self.purger = StagingPurgeManager(settings, db_manager, logger)

    def run_dry_run(self, *, full_reload: bool = False) -> PipelineRunResult:
        """Strictly read-only dry run: inspects watermarks and source counts, writes nothing."""
        from datetime import datetime, timezone
        from uuid import uuid4
        from .models import BatchRunRecord

        with self.db_manager.connect("control", allow_write=False, autocommit=True) as ctl_conn:
            pipeline = self.repo.get_pipeline(ctl_conn, self.settings.pipeline.pipeline_code)
            watermarks = self.repo.list_active_watermarks(ctl_conn, pipeline.pipeline_id)

        synthetic_batch = BatchRunRecord(
            batch_id=0,
            pipeline_id=pipeline.pipeline_id,
            run_guid=uuid4(),
            source_database=self.settings.databases.source_database,
            target_database=self.settings.databases.dw_database,
            status="Running",
            trigger_source="Manual",
            started_at_utc=datetime.now(timezone.utc),
        )
        extraction = self.staging.extract_and_stage_all(
            batch=synthetic_batch,
            watermarks=watermarks,
            full_reload=full_reload,
            dry_run=True,
        )
        return PipelineRunResult(
            batch_id=None,
            status="DryRunSucceeded",
            dry_run=True,
            extraction=extraction,
        )

    def run_pipeline(
        self,
        *,
        trigger_source: TriggerSource = "Manual",
        full_reload: bool = False,
        retry_of_batch_id: int | None = None,
        abandon_stale: bool = False,
        after_stage_hook: Callable[[int], None] | None = None,
        after_dims_hook: Callable[..., None] | None = None,
        after_facts_hook: Callable[..., None] | None = None,
        after_dw_commit_hook: Callable[[int], None] | None = None,
    ) -> PipelineRunResult:
        """Execute full transaction-safe ETL batch with atomic DW publication and atomic Control finalisation.

        Transaction architecture:
          - Staging (stg.*) commits outside the DW publication transaction so failed batches
            remain retained for forensics.
          - Control diagnostics (ctl.BatchRun, ctl.DataQualityResult, ctl.RejectQuarantine)
            commit on lock_conn (autocommit=True) outside the DW publication transaction.
          - All dimension writes, all 5 fact writes, and source-to-DW reconciliation execute
            inside ONE single dw_pub_conn transaction with zero inner commits; dw_pub_conn
            commits ONLY after reconciliation passes, and rolls back on any dim/fact/recon failure.
        """
        def _invoke_hook(hook: Callable[..., None] | None, batch_id: int, dw_conn: Any = None) -> None:
            if hook is None:
                return
            param_count = len(inspect.signature(hook).parameters)
            if param_count >= 2:
                hook(batch_id, dw_conn)
            else:
                hook(batch_id)

        with self.db_manager.connect("control", allow_write=True, autocommit=True) as lock_conn:
            if retry_of_batch_id is not None:
                prior = self.repo.get_batch_run(lock_conn, retry_of_batch_id)
                if prior is None:
                    raise ConfigurationError(f"RetryOfBatchID={retry_of_batch_id} does not exist in ctl.BatchRun.")
                if prior.status not in ("Failed", "Cancelled"):
                    raise ConfigurationError(
                        f"RetryOfBatchID={retry_of_batch_id} has Status='{prior.status}'; only Failed or Cancelled batches can be retried."
                    )
                trigger_source = "Retry"

            try:
                _, batch, watermarks = self.lifecycle.open_batch(
                    lock_conn,
                    trigger_source=trigger_source,
                    retry_of_batch_id=retry_of_batch_id,
                    abandon_stale=abandon_stale,
                )
            except Exception as open_exc:
                err_code = extract_sql_error_code(open_exc) or getattr(open_exc, "error_code", None)
                if self.alert_dispatcher is not None:
                    safe_dispatch_alert(
                        self.alert_dispatcher,
                        build_alert_from_etl_failure(
                            env=self.settings.env,
                            pipeline_code=self.settings.pipeline.pipeline_code,
                            exc=open_exc,
                            batch_id=None,
                            full_reload=full_reload,
                            error_code=err_code,
                        ),
                        logger=self.logger,
                    )
                raise
            metrics = BatchMetrics()
            use_source_snapshot = bool(self.settings.pipeline.use_source_snapshot_isolation)
            src_snap_ctx = None
            src_snap_conn = None
            try:
                if use_source_snapshot:
                    # Open with autocommit=True so verify_database_gate() does not start an implicit
                    # READ COMMITTED transaction, then set SNAPSHOT before switching autocommit=False.
                    src_snap_ctx = self.db_manager.connect("source", allow_write=False, autocommit=True)
                    src_snap_conn = src_snap_ctx.__enter__()
                    snap_cur = src_snap_conn.cursor()
                    try:
                        snap_cur.execute("SET TRANSACTION ISOLATION LEVEL SNAPSHOT;")
                    finally:
                        snap_cur.close()
                    src_snap_conn.autocommit = False
                    self.logger.info(
                        "Activated source SNAPSHOT isolation transaction for extraction and reconciliation.",
                        step="INIT",
                        batch_id=batch.batch_id,
                        source_snapshot_isolation=True,
                    )

                # 1. Extract & Stage (committed BatchID-scoped outside DW publication txn)
                extraction = self.staging.extract_and_stage_all(
                    batch=batch,
                    watermarks=watermarks,
                    full_reload=full_reload,
                    dry_run=False,
                    src_conn=src_snap_conn,
                )
                metrics.rows_extracted = extraction.total_rows_extracted
                metrics.rows_staged = extraction.total_rows_staged

                if after_stage_hook is not None:
                    after_stage_hook(batch.batch_id)

                # 2. Staging DQ & Core Disappearance (diagnostics persisted on lock_conn)
                with self.db_manager.connect("dw", allow_write=False, autocommit=True) as dw_ro:
                    dq_summary = self.dq.validate_batch(dw_ro, lock_conn, batch=batch)
                metrics.rows_rejected += dq_summary.quarantined_rows

                # 3-5. Atomic DW Publication: Dims + Facts + Reconciliation in ONE DW transaction
                with self.db_manager.connect("dw", allow_write=True, autocommit=False) as dw_pub_conn:
                    try:
                        dim_summary = self.dimensions.load_all_dimensions(
                            batch=batch, dw_conn=dw_pub_conn, commit=False
                        )
                        metrics.rows_inserted += dim_summary.total_inserted
                        metrics.rows_updated += dim_summary.total_updated

                        _invoke_hook(after_dims_hook, batch.batch_id, dw_pub_conn)

                        fact_summary = self.facts.load_all_facts(
                            batch=batch, dw_conn=dw_pub_conn, ctl_conn=lock_conn, commit=False
                        )
                        metrics.rows_inserted += fact_summary.total_inserted
                        metrics.rows_updated += fact_summary.total_updated
                        metrics.rows_rejected += fact_summary.total_quarantined

                        _invoke_hook(after_facts_hook, batch.batch_id, dw_pub_conn)

                        if src_snap_conn is not None:
                            recon_summary = self.reconciler.reconcile_batch(
                                lock_conn, batch=batch, src_conn=src_snap_conn, dw_conn=dw_pub_conn
                            )
                        else:
                            with self.db_manager.connect("source", allow_write=False, autocommit=True) as src_ro:
                                recon_summary = self.reconciler.reconcile_batch(
                                    lock_conn, batch=batch, src_conn=src_ro, dw_conn=dw_pub_conn
                                )

                        # Commit DW publication ONLY after all dims, facts, and 19 recon checks pass
                        dw_pub_conn.commit()
                    except Exception:
                        try:
                            dw_pub_conn.rollback()
                        except Exception:
                            pass
                        raise

                # Release source SNAPSHOT transaction immediately after reconciliation & DW commit
                # to minimize tempdb version-store retention (never hold across control finalisation).
                if src_snap_conn is not None:
                    try:
                        src_snap_conn.commit()
                    finally:
                        src_snap_ctx.__exit__(None, None, None)
                        src_snap_ctx = None
                        src_snap_conn = None

                if after_dw_commit_hook is not None:
                    after_dw_commit_hook(batch.batch_id)

                # 6. Atomic BatchRun=Succeeded + all 14 watermarks
                finalisation = self.lifecycle.finalise_batch_atomically(
                    batch=batch,
                    metrics=metrics,
                    watermark_updates=extraction.watermark_updates,
                )
                return PipelineRunResult(
                    batch_id=batch.batch_id,
                    status=finalisation.status,
                    dry_run=False,
                    extraction=extraction,
                    dq=dq_summary,
                    dimensions=dim_summary,
                    facts=fact_summary,
                    reconciliation=recon_summary,
                    finalisation=finalisation,
                )
            except Exception as exc:
                if src_snap_conn is not None:
                    try:
                        src_snap_conn.rollback()
                    except Exception:
                        pass
                # If not already marked Failed inside finalise_batch_atomically, persist Failed now
                err_code = extract_sql_error_code(exc) or getattr(exc, "error_code", None) or 54020
                try:
                    current = self.repo.get_batch_run(lock_conn, batch.batch_id)
                    if current is not None and current.status == "Running":
                        self.lifecycle.fail_batch(
                            batch_id=batch.batch_id,
                            error_code=err_code,
                            error_message=str(exc),
                            metrics=metrics,
                        )
                except Exception:
                    pass
                if self.alert_dispatcher is not None:
                    cons_failures = 0
                    dq_fails = 0
                    try:
                        dcur = lock_conn.cursor()
                        try:
                            dcur.execute(
                                "SELECT TOP 20 [Status] FROM [ctl].[BatchRun] WHERE [PipelineID] = ? ORDER BY [BatchID] DESC;",
                                batch.pipeline_id,
                            )
                            for row in dcur.fetchall():
                                if str(row[0]) == "Failed":
                                    cons_failures += 1
                                else:
                                    break
                            dcur.execute(
                                "SELECT COUNT(*) FROM [ctl].[DataQualityResult] WHERE [BatchID] = ? AND [Passed] = 0;",
                                batch.batch_id,
                            )
                            dq_fails = int(dcur.fetchone()[0])
                        finally:
                            dcur.close()
                    except Exception:
                        pass
                    safe_dispatch_alert(
                        self.alert_dispatcher,
                        build_alert_from_etl_failure(
                            env=self.settings.env,
                            pipeline_code=self.settings.pipeline.pipeline_code,
                            exc=exc,
                            batch_id=batch.batch_id,
                            full_reload=full_reload,
                            error_code=err_code,
                            consecutive_failures=cons_failures,
                            dq_failures=dq_fails,
                        ),
                        logger=self.logger,
                    )
                raise
            finally:
                if src_snap_ctx is not None:
                    try:
                        src_snap_ctx.__exit__(None, None, None)
                    except Exception:
                        pass
                self.lifecycle.release_lock(lock_conn)

    def purge_staging(self, *, dry_run: bool = True) -> PurgeSummary:
        """Separate explicit staging purge (never invoked implicitly during run_pipeline)."""
        return self.purger.purge_expired_staging(dry_run=dry_run)
