"""Offline unit tests for Phase 8B.6 DQ thresholds, OTIF report, purge eligibility, and CLI flags."""

from __future__ import annotations

import importlib.util
import sys
from datetime import datetime, timedelta
from decimal import Decimal
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.dq.validator import classify_disappearance_severity
from src.etl.reconcile import compute_otif_report
from src.etl.stage.purge import is_batch_purge_eligible


def _load_cli_module():
    cli_path = ETL_PYTHON_ROOT / "scripts" / "run_etl.py"
    spec = importlib.util.spec_from_file_location("run_etl_cli", cli_path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_core_disappearance_threshold_classification():
    # 0 missing -> Info / Pass
    pct, sev, passed = classify_disappearance_severity(missing_count=0, dw_active_count=100)
    assert (pct, sev, passed) == (Decimal("0.0000"), "Info", True)

    # Exactly 5.0% -> Warning / Pass (<= 5%)
    pct, sev, passed = classify_disappearance_severity(missing_count=5, dw_active_count=100)
    assert (pct, sev, passed) == (Decimal("5.0000"), "Warning", True)

    # 5.1% -> Critical / Fail (> 5%)
    pct, sev, passed = classify_disappearance_severity(missing_count=6, dw_active_count=100)
    assert (pct, sev, passed) == (Decimal("6.0000"), "Critical", False)


def test_otif_unknown_outcome_report_calculation():
    rep = compute_otif_report(
        total_lines=2607,
        cancelled_lines=90,
        known_otif_lines=2083,
        known_otif_passed=1000,
        unknown_otif_line_count=434,
    )
    assert rep.unknown_otif_line_count == 434
    assert rep.unknown_otif_pct == Decimal("17.24")
    assert rep.known_otif_rate_pct == Decimal("48.01")


def test_staging_purge_eligibility_rules():
    now = datetime(2027, 1, 10, 0, 0, 0)
    past = now - timedelta(days=1)
    future = now + timedelta(days=1)

    assert is_batch_purge_eligible(status="Succeeded", staging_retained_until_utc=past, as_of_utc=now) is True
    assert is_batch_purge_eligible(status="Succeeded", staging_retained_until_utc=now, as_of_utc=now) is True
    assert is_batch_purge_eligible(status="Succeeded", staging_retained_until_utc=future, as_of_utc=now) is False
    # Failed, Running, Cancelled batches are NEVER purge-eligible
    assert is_batch_purge_eligible(status="Failed", staging_retained_until_utc=past, as_of_utc=now) is False
    assert is_batch_purge_eligible(status="Running", staging_retained_until_utc=past, as_of_utc=now) is False
    assert is_batch_purge_eligible(status="Cancelled", staging_retained_until_utc=past, as_of_utc=now) is False
    assert is_batch_purge_eligible(status="Succeeded", staging_retained_until_utc=None, as_of_utc=now) is False


def test_cli_parser_rejects_conflicting_purge_flags():
    cli = _load_cli_module()
    parser = cli.build_parser()
    args = parser.parse_args(["--env", "test", "--dry-run", "--full-reload", "--verbose"])
    assert args.env == "test" and args.dry_run is True and args.full_reload is True and args.verbose is True

    with pytest.raises(SystemExit) as exc_info:
        cli.main(["--env", "test", "--purge-staging", "--full-reload"])
    assert exc_info.value.code == 2

    with pytest.raises(SystemExit) as exc_info2:
        cli.main(["--env", "test", "--purge-staging", "--retry-of", "5"])
    assert exc_info2.value.code == 2
