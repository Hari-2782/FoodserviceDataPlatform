"""Enterprise CLI runner for the FoodserviceDataPlatform Phase 8B ETL framework.

Examples:
    python 02_ETL/Python/scripts/run_etl.py --env test --dry-run
    python 02_ETL/Python/scripts/run_etl.py --env test --pipeline ETL_FOODSERVICE_DW
    python 02_ETL/Python/scripts/run_etl.py --env test --retry-of 42
    python 02_ETL/Python/scripts/run_etl.py --env test --purge-staging --dry-run
"""

from __future__ import annotations

import argparse
import json
import logging
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.config import load_etl_settings
from src.etl.db import DatabaseConnectionManager
from src.etl.exceptions import (
    ConcurrencyLockError,
    ConfigurationError,
    DataQualityError,
    SafetyAbortError,
)
from src.etl.logging_config import configure_etl_logging
from src.etl.monitoring.alerts import (
    build_alert_from_etl_failure,
    build_configured_dispatcher,
    safe_dispatch_alert,
)
from src.etl.runner import EtlOrchestrator


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="FoodserviceDataPlatform Enterprise ETL Runner (Windows Auth default)."
    )
    parser.add_argument("--env", choices=("test", "dev"), default="test", help="Target environment (default: test).")
    parser.add_argument("--pipeline", default="ETL_FOODSERVICE_DW", help="PipelineCode in ctl.Pipeline.")
    parser.add_argument("--dry-run", action="store_true", help="Read-only dry run; writes nothing.")
    parser.add_argument("--full-reload", action="store_true", help="Ignore existing watermarks and re-extract full source.")
    parser.add_argument("--retry-of", type=int, default=None, help="Retry a prior Failed/Cancelled BatchID with a new BatchID.")
    parser.add_argument("--purge-staging", action="store_true", help="Run standalone 7-day staging purge (never combined with ETL load).")
    parser.add_argument("--abandon-stale", action="store_true", help="Mark stale Running batches Failed (54001) before opening a new run.")
    parser.add_argument("--allow-production-writes", action="store_true", help="Explicit unlock required for env=dev writes.")
    parser.add_argument("--dispatch-alerts", action="store_true", help="Emit structured alert events on failure (external delivery remains disabled unless ETL_ALERTS_ENABLED=true).")
    parser.add_argument("--verbose", action="store_true", help="Enable verbose logging.")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.purge_staging and (args.full_reload or args.retry_of is not None):
        parser.error("--purge-staging cannot be combined with --full-reload or --retry-of.")

    settings = load_etl_settings(
        env=args.env,
        auth_mode="windows",
        allow_production_writes=args.allow_production_writes,
    )
    if args.pipeline != settings.pipeline.pipeline_code:
        raise ConfigurationError(
            f"Requested --pipeline '{args.pipeline}' does not match configured '{settings.pipeline.pipeline_code}'."
        )

    logger = configure_etl_logging(
        env=settings.env,
        log_dir=settings.log_dir,
        level=logging.DEBUG if args.verbose else logging.INFO,
        enable_file=not args.dry_run,
    )
    db_mgr = DatabaseConnectionManager(settings)
    alert_dispatcher = (
        build_configured_dispatcher(
            settings.env,
            log_dir=settings.log_dir,
            logger_sink=lambda payload: logger.warning("ETL alert event emitted.", step="ALERT", **payload),
        )
        if args.dispatch_alerts
        else None
    )
    orchestrator = EtlOrchestrator(settings, db_mgr, logger, alert_dispatcher=alert_dispatcher)

    try:
        if args.purge_staging:
            purge_res = orchestrator.purge_staging(dry_run=args.dry_run)
            print(json.dumps(purge_res.model_dump(mode="json"), indent=2))
            return 0

        if args.dry_run:
            res = orchestrator.run_dry_run(full_reload=args.full_reload)
            print(json.dumps(res.model_dump(mode="json"), indent=2))
            return 0

        res = orchestrator.run_pipeline(
            full_reload=args.full_reload,
            retry_of_batch_id=args.retry_of,
            abandon_stale=args.abandon_stale,
        )
        print(json.dumps(res.model_dump(mode="json"), indent=2))
        return 0
    except ConfigurationError as exc:
        logger.error("ETL configuration error.", error=str(exc))
        safe_dispatch_alert(
            alert_dispatcher,
            build_alert_from_etl_failure(
                env=settings.env,
                pipeline_code=settings.pipeline.pipeline_code,
                exc=exc,
                full_reload=args.full_reload,
                error_code=2,
            ),
            logger=logger,
        )
        return 2
    except SafetyAbortError as exc:
        logger.error("ETL safety gate aborted execution.", error=str(exc))
        safe_dispatch_alert(
            alert_dispatcher,
            build_alert_from_etl_failure(
                env=settings.env,
                pipeline_code=settings.pipeline.pipeline_code,
                exc=exc,
                full_reload=args.full_reload,
                error_code=3,
            ),
            logger=logger,
        )
        return 3
    except DataQualityError as exc:
        logger.error("ETL data quality or reconciliation failure.", error=str(exc))
        return 4
    except ConcurrencyLockError as exc:
        logger.error("ETL concurrency lock or stale batch error.", error=str(exc))
        return 5
    except Exception as exc:
        logger.error("Unexpected ETL failure.", error=str(exc))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
