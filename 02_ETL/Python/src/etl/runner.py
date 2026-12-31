"""End-to-end Phase 8B ETL Orchestrator: Source -> Extract -> Stage -> DQ -> Dims -> Facts -> Reconcile -> Finalise."""

from __future__ import annotations

from typing import Callable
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
    ) -> None:
        self.settings = settings
        self.db_manager = db_manager
        self.logger = logger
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
        after_facts_hook: Callable[[int], None] | None = None,
    ) -> PipelineRunResult:
        """Execute full transaction-safe ETL batch with DQ, reconciliation, and atomic finalisation."""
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

            _, batch, watermarks = self.lifecycle.open_batch(
                lock_conn,
                trigger_source=trigger_source,
                retry_of_batch_id=retry_of_batch_id,
                abandon_stale=abandon_stale,
            )
            metrics = BatchMetrics()
            try:
                # 1. Extract & Stage
                extraction = self.staging.extract_and_stage_all(
                    batch=batch, watermarks=watermarks, full_reload=full_reload, dry_run=False
                )
                metrics.rows_extracted = extraction.total_rows_extracted
                metrics.rows_staged = extraction.total_rows_staged

                if after_stage_hook is not None:
                    after_stage_hook(batch.batch_id)

                # 2. Staging DQ & Core Disappearance
                with self.db_manager.connect("dw", allow_write=False, autocommit=True) as dw_ro:
                    dq_summary = self.dq.validate_batch(dw_ro, lock_conn, batch=batch)
                metrics.rows_rejected += dq_summary.quarantined_rows

                # 3. Dimensions
                dim_summary = self.dimensions.load_all_dimensions(batch=batch)
                metrics.rows_inserted += dim_summary.total_inserted
                metrics.rows_updated += dim_summary.total_updated

                # 4. Facts
                fact_summary = self.facts.load_all_facts(batch=batch)
                metrics.rows_inserted += fact_summary.total_inserted
                metrics.rows_updated += fact_summary.total_updated
                metrics.rows_rejected += fact_summary.total_quarantined

                if after_facts_hook is not None:
                    after_facts_hook(batch.batch_id)

                # 5. Source-to-Warehouse Reconciliation (all 4 recon views + fact parity)
                recon_summary = self.reconciler.reconcile_batch(lock_conn, batch=batch)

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
                raise
            finally:
                self.lifecycle.release_lock(lock_conn)

    def purge_staging(self, *, dry_run: bool = True) -> PurgeSummary:
        """Separate explicit staging purge (never invoked implicitly during run_pipeline)."""
        return self.purger.purge_expired_staging(dry_run=dry_run)
