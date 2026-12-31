"""Strictly read-only ETL operational health report CLI.

Exit codes:
    0 = HEALTHY
    1 = WARNING
    2 = CRITICAL
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.config import load_etl_settings
from src.etl.db import DatabaseConnectionManager
from src.etl.monitoring.health import HealthEvaluator, HealthThresholds


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Read-only ETL health report CLI.")
    parser.add_argument("--env", choices=("test", "dev"), default="test")
    parser.add_argument("--format", choices=("json", "text"), default="json")
    parser.add_argument("--stale-minutes", type=int, default=60)
    parser.add_argument("--warn-lag-hours", type=float, default=26.0)
    parser.add_argument("--crit-lag-hours", type=float, default=48.0)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    settings = load_etl_settings(env=args.env, auth_mode="windows", allow_production_writes=False)
    db_mgr = DatabaseConnectionManager(settings)
    thresholds = HealthThresholds(
        stale_running_minutes=args.stale_minutes,
        warning_watermark_lag_hours=args.warn_lag_hours,
        critical_watermark_lag_hours=args.crit_lag_hours,
    )
    report = HealthEvaluator(settings, db_mgr, thresholds=thresholds).collect()

    if args.format == "text":
        print(f"ETL HEALTH [{report.env.upper()}]: {report.status} (exit={report.exit_code})")
        print(f"  Pipeline            : {report.pipeline_code}")
        print(f"  Last Batch          : {report.last_batch.batch_id if report.last_batch else 'None'} ({report.last_batch.status if report.last_batch else 'N/A'})")
        print(f"  Last Success        : {report.last_success.batch_id if report.last_success else 'None'} (duration={report.last_success.duration_seconds if report.last_success else 'N/A'}s)")
        print(f"  Failed (24h) / Cons : {report.failed_batches_24h} / {report.consecutive_failures}")
        print(f"  Stale Running IDs   : {report.stale_running_batch_ids}")
        print(f"  Watermarks (Uninit) : {report.active_watermarks} ({report.uninitialized_watermarks}) | MaxLag={report.max_watermark_lag_hours}h")
        print(f"  DQ Fails / Quar     : {report.dq_failures_last_batch} / {report.quarantine_rows_last_batch}")
        if report.otif_report:
            print(f"  OTIF Known / Unk%   : {report.otif_report.known_otif_lines} ({report.otif_report.known_otif_rate_pct}%) / {report.otif_report.unknown_otif_line_count} ({report.otif_report.unknown_otif_pct}%)")
        for reason in report.reasons:
            print(f"  - {reason}")
    else:
        print(json.dumps(report.model_dump(mode="json"), indent=2))

    return report.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
