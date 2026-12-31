"""Offline unit tests for Phase 9 scheduler wrapper safety and Phase 10 health thresholds."""

from __future__ import annotations

import sys
from datetime import datetime
from decimal import Decimal
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.monitoring.health import (
    HealthThresholds,
    LastBatchSummary,
    evaluate_health_status,
)
from src.etl.reconcile import compute_otif_report


def _batch(status: str = "Succeeded", batch_id: int = 10, error_code: int | None = None) -> LastBatchSummary:
    return LastBatchSummary(
        batch_id=batch_id,
        status=status,
        started_at_utc=datetime(2027, 1, 1, 0, 0, 0),
        ended_at_utc=datetime(2027, 1, 1, 0, 0, 10) if status != "Running" else None,
        duration_seconds=10.0 if status != "Running" else None,
        error_code=error_code,
    )


def test_health_status_healthy_warning_and_critical_thresholds():
    t = HealthThresholds()
    normal_otif = compute_otif_report(
        total_lines=2607, cancelled_lines=90, known_otif_lines=2083, known_otif_passed=1500, unknown_otif_line_count=434
    )  # 17.24% <= 20%

    # HEALTHY (0)
    st, code, _ = evaluate_health_status(
        last_batch=_batch("Succeeded"),
        last_success=_batch("Succeeded"),
        consecutive_failures=0,
        stale_running_batch_ids=[],
        uninitialized_watermarks=0,
        max_watermark_lag_hours=2.0,
        dq_failures_last_batch=0,
        quarantine_rows_last_batch=0,
        otif_report=normal_otif,
        thresholds=t,
    )
    assert (st, code) == ("HEALTHY", 0)

    # WARNING (1): single latest failure after prior success
    st, code, _ = evaluate_health_status(
        last_batch=_batch("Failed", batch_id=11, error_code=53005),
        last_success=_batch("Succeeded", batch_id=10),
        consecutive_failures=1,
        stale_running_batch_ids=[],
        uninitialized_watermarks=0,
        max_watermark_lag_hours=5.0,
        dq_failures_last_batch=1,
        quarantine_rows_last_batch=0,
        otif_report=normal_otif,
        thresholds=t,
    )
    assert (st, code) == ("WARNING", 1)

    # WARNING (1): watermark lag > 26h
    st, code, _ = evaluate_health_status(
        last_batch=_batch("Succeeded"),
        last_success=_batch("Succeeded"),
        consecutive_failures=0,
        stale_running_batch_ids=[],
        uninitialized_watermarks=0,
        max_watermark_lag_hours=30.0,
        dq_failures_last_batch=0,
        quarantine_rows_last_batch=0,
        otif_report=normal_otif,
        thresholds=t,
    )
    assert (st, code) == ("WARNING", 1)

    # CRITICAL (2): stale Running batch
    st, code, reasons = evaluate_health_status(
        last_batch=_batch("Running"),
        last_success=_batch("Succeeded"),
        consecutive_failures=0,
        stale_running_batch_ids=[12],
        uninitialized_watermarks=0,
        max_watermark_lag_hours=1.0,
        dq_failures_last_batch=0,
        quarantine_rows_last_batch=0,
        otif_report=normal_otif,
        thresholds=t,
    )
    assert (st, code) == ("CRITICAL", 2)
    assert any("Stale Running" in r for r in reasons)

    # CRITICAL (2): >= 2 consecutive failures
    st, code, _ = evaluate_health_status(
        last_batch=_batch("Failed", batch_id=12),
        last_success=_batch("Succeeded", batch_id=10),
        consecutive_failures=2,
        stale_running_batch_ids=[],
        uninitialized_watermarks=0,
        max_watermark_lag_hours=1.0,
        dq_failures_last_batch=0,
        quarantine_rows_last_batch=0,
        otif_report=normal_otif,
        thresholds=t,
    )
    assert (st, code) == ("CRITICAL", 2)

    # CRITICAL (2): UnknownOTIFPct > 30%
    high_unk_otif = compute_otif_report(
        total_lines=100, cancelled_lines=0, known_otif_lines=60, known_otif_passed=60, unknown_otif_line_count=40
    )
    st, code, _ = evaluate_health_status(
        last_batch=_batch("Succeeded"),
        last_success=_batch("Succeeded"),
        consecutive_failures=0,
        stale_running_batch_ids=[],
        uninitialized_watermarks=0,
        max_watermark_lag_hours=1.0,
        dq_failures_last_batch=0,
        quarantine_rows_last_batch=0,
        otif_report=high_unk_otif,
        thresholds=t,
    )
    assert (st, code) == ("CRITICAL", 2)


def _strip_ps_comments(text: str) -> str:
    import re
    no_block = re.sub(r"<#.*?#>", "", text, flags=re.DOTALL)
    return "\n".join(line for line in no_block.splitlines() if not line.lstrip().startswith("#"))


def test_scheduler_wrapper_and_task_definition_safety_invariants():
    wrapper_code = _strip_ps_comments((ETL_PYTHON_ROOT / "scripts" / "scheduled_etl_wrapper.ps1").read_text(encoding="utf-8"))
    assert "--allow-production-writes" not in wrapper_code
    assert "--abandon-stale" not in wrapper_code
    assert "124" in wrapper_code  # timeout exit code
    assert "-FullReload" in wrapper_code or "$FullReload" in wrapper_code
    assert "--full-reload" in wrapper_code

    reg_code = _strip_ps_comments((REPO_ROOT / "05_Deployment" / "Scheduler" / "register_etl_scheduled_task.ps1").read_text(encoding="utf-8"))
    assert "IgnoreNew" in reg_code
    assert "StartWhenAvailable" in reg_code
    assert "--allow-production-writes" not in reg_code
    assert "--abandon-stale" not in reg_code
    assert "$FullReload" in reg_code
