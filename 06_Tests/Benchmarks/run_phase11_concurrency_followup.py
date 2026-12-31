"""Phase 11 Follow-up Concurrency Experiments (Disposable DE_FOOD_SOURCE_BENCH_TEST only).

Tests:
1. Late inserts and updates under current source settings (RCSI=0, SNAPSHOT=OFF).
2. Late update beyond 300s lookback changing NO reconciled count or total (silent drift vs --full-reload).
3. Header/line write BETWEEN extraction queries under SNAPSHOT isolation.

Writes ONLY to DE_FOOD_SOURCE_BENCH_TEST, DE_FOOD_DW_TEST, and DE_FOOD_CONTROL_TEST.
"""

from __future__ import annotations

import json
import sys
import threading
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

import pyodbc

REPO_ROOT = Path(__file__).resolve().parents[2]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from run_phase11_benchmarks import (
    _bench_settings,
    _insert_reconciled_sales_order,
    _open_bench_writer,
    _reset_dw_and_control_test,
)
from src.etl.db import DatabaseConnectionManager
from src.etl.exceptions import DataQualityError
from src.etl.extract.specs import ALL_STAGING_TARGETS
from src.etl.logging_config import configure_etl_logging
from src.etl.models import BatchMetrics
from src.etl.runner import EtlOrchestrator


def _get_source_and_dw_order_status(
    settings,
    db_mgr: DatabaseConnectionManager,
    sales_order_id: int,
) -> tuple[str, list[str]]:
    src = _open_bench_writer(settings, autocommit=True)
    try:
        sc = src.cursor()
        sc.execute("SELECT OrderStatus FROM sales.SalesOrder WHERE SalesOrderID = ?;", sales_order_id)
        src_status = str(sc.fetchone()[0])
        sc.close()
    finally:
        src.close()

    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw:
        dc = dw.cursor()
        dc.execute(
            "SELECT DISTINCT OrderStatus FROM [dw].[FactSales] WHERE SalesOrderID = ? ORDER BY OrderStatus;",
            sales_order_id,
        )
        dw_statuses = [str(r[0]) for r in dc.fetchall()]
        dc.close()
    return src_status, dw_statuses


def _pick_sample_sales_order(settings) -> tuple[int, str, int]:
    conn = _open_bench_writer(settings, autocommit=True)
    try:
        cur = conn.cursor()
        cur.execute(
            """
            SELECT TOP 1 so.SalesOrderID, so.OrderStatus, COUNT(sol.SalesOrderLineID) AS line_cnt
            FROM sales.SalesOrder so
            JOIN sales.SalesOrderLine sol ON sol.SalesOrderID = so.SalesOrderID
            WHERE so.IsDeleted = 0 AND sol.IsDeleted = 0 AND so.OrderStatus IN ('Confirmed', 'Picking')
            GROUP BY so.SalesOrderID, so.OrderStatus
            ORDER BY so.SalesOrderID ASC;
            """
        )
        row = cur.fetchone()
        cur.close()
        return int(row[0]), str(row[1]), int(row[2])
    finally:
        conn.close()


def _flip_status(status: str) -> str:
    return "Picking" if status == "Confirmed" else "Confirmed"


def run_followup() -> dict[str, Any]:
    settings = _bench_settings()
    db_mgr = DatabaseConnectionManager(settings)
    logger = configure_etl_logging(env="test", enable_file=False)
    orch = EtlOrchestrator(settings, db_mgr, logger)

    # Verify BENCH_TEST starts with RCSI=0 and SNAPSHOT=OFF (matching current DE_FOOD_SOURCE_DEV settings)
    chk_conn = _open_bench_writer(settings, autocommit=True)
    try:
        cc = chk_conn.cursor()
        cc.execute(
            "SELECT is_read_committed_snapshot_on, snapshot_isolation_state_desc "
            "FROM sys.databases WHERE name = 'DE_FOOD_SOURCE_BENCH_TEST';"
        )
        rcsi_on, snap_state = cc.fetchone()
        cc.close()
        assert int(rcsi_on) == 0 and str(snap_state) == "OFF"
    finally:
        chk_conn.close()

    report: dict[str, Any] = {
        "started_at_utc": datetime.now(timezone.utc).isoformat(),
        "initial_bench_isolation": {"rcsi": int(rcsi_on), "snapshot": str(snap_state)},
    }

    # Baseline clean load
    _reset_dw_and_control_test(db_mgr)
    b0 = orch.run_pipeline(trigger_source="Test")
    assert b0.status == "Succeeded"

    # ------------------------------------------------------------------
    # PART A: Late inserts & updates under CURRENT source settings (RCSI=0, SNAPSHOT=OFF)
    # ------------------------------------------------------------------
    rc_results: dict[str, Any] = {}

    # A1: Uncommitted INSERT (ModifiedAtUtc = now - 60s) held 2.0s during extraction -> reader blocks then sees row
    inserted_ev = threading.Event()
    writer_err: list[str] = []

    def _delayed_insert_writer(tag: str, offset_sec: int, hold_sec: float) -> None:
        w = _open_bench_writer(settings, autocommit=False)
        try:
            ts = datetime.now(timezone.utc).replace(tzinfo=None) - timedelta(seconds=offset_sec)
            _insert_reconciled_sales_order(w, tag=tag, modified_at_utc=ts)
            inserted_ev.set()
            time.sleep(hold_sec)
            w.commit()
        except Exception as exc:
            writer_err.append(str(exc))
            w.rollback()
        finally:
            w.close()

    t_w1 = threading.Thread(target=_delayed_insert_writer, args=("RC-INS-60", 60, 2.0), daemon=True)
    t_w1.start()
    assert inserted_ev.wait(timeout=10)
    b_a1 = orch.run_pipeline(trigger_source="Test")
    t_w1.join(timeout=10)
    sol_t_a1 = next(t.duration_ms for t in b_a1.extraction.targets if t.target_name == "SalesOrderLine")
    rc_results["a1_insert_inside_300s_rcsi_off"] = {
        "writer_hold_ms": 2000,
        "sales_order_line_extract_ms": sol_t_a1,
        "blocked_on_x_lock": sol_t_a1 >= 1800,
        "batch_status": b_a1.status,
        "fact_sales_inserted_same_batch": next(f.rows_inserted for f in b_a1.facts.facts if f.fact_name == "FactSales"),
        "writer_errors": list(writer_err),
    }

    # A2: Uncommitted INSERT (ModifiedAtUtc = now - 600s, beyond lookback) held 2.0s -> reader blocks, then predicate excludes it, recon catches it
    inserted_ev.clear()
    writer_err.clear()
    t_w2 = threading.Thread(target=_delayed_insert_writer, args=("RC-INS-600", 600, 2.0), daemon=True)
    t_w2.start()
    assert inserted_ev.wait(timeout=10)
    t0_a2 = time.perf_counter()
    a2_outcome = "Succeeded"
    a2_err = None
    try:
        orch.run_pipeline(trigger_source="Test")
    except DataQualityError as exc:
        a2_outcome = "Failed_Reconciliation_Caught_Missed_Insert"
        a2_err = str(exc)
    a2_ms = round((time.perf_counter() - t0_a2) * 1000.0, 1)
    t_w2.join(timeout=10)
    b_a2_rec = orch.run_pipeline(trigger_source="Test", full_reload=True)
    rc_results["a2_insert_beyond_300s_rcsi_off"] = {
        "writer_hold_ms": 2000,
        "total_run_ms": a2_ms,
        "outcome": a2_outcome,
        "error": a2_err,
        "full_reload_status": b_a2_rec.status,
        "full_reload_fact_sales_inserted": next(f.rows_inserted for f in b_a2_rec.facts.facts if f.fact_name == "FactSales"),
        "writer_errors": list(writer_err),
    }

    # A3: Uncommitted UPDATE (non-reconciled OrderStatus, ModifiedAtUtc = now - 60s) held 2.0s -> reader blocks then updates DW
    so_id, orig_status, so_lines = _pick_sample_sales_order(settings)
    new_status_a3 = _flip_status(orig_status)
    inserted_ev.clear()
    writer_err.clear()

    def _delayed_update_writer(target_so_id: int, target_status: str, offset_sec: int, hold_sec: float) -> None:
        w = _open_bench_writer(settings, autocommit=False)
        try:
            ts = datetime.now(timezone.utc).replace(tzinfo=None) - timedelta(seconds=offset_sec)
            cur = w.cursor()
            cur.execute(
                "UPDATE sales.SalesOrder SET OrderStatus = ?, ModifiedAtUtc = ? WHERE SalesOrderID = ?;",
                target_status, ts, target_so_id,
            )
            cur.close()
            inserted_ev.set()
            time.sleep(hold_sec)
            w.commit()
        except Exception as exc:
            writer_err.append(str(exc))
            w.rollback()
        finally:
            w.close()

    t_w3 = threading.Thread(target=_delayed_update_writer, args=(so_id, new_status_a3, 60, 2.0), daemon=True)
    t_w3.start()
    assert inserted_ev.wait(timeout=10)
    b_a3 = orch.run_pipeline(trigger_source="Test")
    t_w3.join(timeout=10)
    sol_t_a3 = next(t.duration_ms for t in b_a3.extraction.targets if t.target_name == "SalesOrderLine")
    src_st_a3, dw_st_a3 = _get_source_and_dw_order_status(settings, db_mgr, so_id)
    rc_results["a3_update_inside_300s_rcsi_off"] = {
        "sales_order_id": so_id,
        "lines_on_order": so_lines,
        "writer_hold_ms": 2000,
        "sales_order_line_extract_ms": sol_t_a3,
        "blocked_on_x_lock": sol_t_a3 >= 1800,
        "batch_status": b_a3.status,
        "fact_sales_updated_same_batch": next(f.rows_updated for f in b_a3.facts.facts if f.fact_name == "FactSales"),
        "source_status": src_st_a3,
        "dw_statuses": dw_st_a3,
        "writer_errors": list(writer_err),
    }

    # A4: Uncommitted UPDATE (non-reconciled OrderStatus, ModifiedAtUtc = now - 600s) held 2.0s -> blocks, misses, silent drift!
    new_status_a4 = _flip_status(new_status_a3)
    inserted_ev.clear()
    writer_err.clear()
    t_w4 = threading.Thread(target=_delayed_update_writer, args=(so_id, new_status_a4, 600, 2.0), daemon=True)
    t_w4.start()
    assert inserted_ev.wait(timeout=10)
    b_a4 = orch.run_pipeline(trigger_source="Test")
    t_w4.join(timeout=10)
    sol_t_a4 = next(t.duration_ms for t in b_a4.extraction.targets if t.target_name == "SalesOrderLine")
    src_st_a4_after_inc, dw_st_a4_after_inc = _get_source_and_dw_order_status(settings, db_mgr, so_id)
    b_a4_full = orch.run_pipeline(trigger_source="Test", full_reload=True)
    src_st_a4_after_full, dw_st_a4_after_full = _get_source_and_dw_order_status(settings, db_mgr, so_id)
    rc_results["a4_update_beyond_300s_rcsi_off"] = {
        "sales_order_id": so_id,
        "writer_hold_ms": 2000,
        "sales_order_line_extract_ms": sol_t_a4,
        "blocked_on_x_lock": sol_t_a4 >= 1800,
        "incremental_batch_status": b_a4.status,
        "after_incremental_source_status": src_st_a4_after_inc,
        "after_incremental_dw_statuses": dw_st_a4_after_inc,
        "silent_drift_after_incremental": dw_st_a4_after_inc != [src_st_a4_after_inc],
        "full_reload_status": b_a4_full.status,
        "full_reload_fact_sales_updated": next(f.rows_updated for f in b_a4_full.facts.facts if f.fact_name == "FactSales"),
        "after_full_reload_dw_statuses": dw_st_a4_after_full,
        "corrected_by_full_reload": dw_st_a4_after_full == [src_st_a4_after_full],
    }

    # A5: Lock timeout proof under RCSI=0 when OLTP holds uncommitted lock longer than reader LOCK_TIMEOUT (1500ms)
    w_hold = _open_bench_writer(settings, autocommit=False)
    lock_timeout_err = None
    try:
        cur = w_hold.cursor()
        cur.execute("UPDATE sales.SalesOrder SET OrderStatus = ? WHERE SalesOrderID = ?;", _flip_status(new_status_a4), so_id)
        cur.close()
        with db_mgr.connect("source", allow_write=False, autocommit=True) as rconn:
            rcur = rconn.cursor()
            rcur.execute("SET LOCK_TIMEOUT 1500;")
            try:
                rcur.execute("SELECT OrderStatus FROM sales.SalesOrder WHERE SalesOrderID = ?;", so_id)
                rcur.fetchall()
            except pyodbc.Error as exc:
                lock_timeout_err = str(exc)
            finally:
                rcur.close()
        w_hold.rollback()
    finally:
        w_hold.close()
    rc_results["a5_lock_timeout_1222_rcsi_off"] = {
        "hit_lock_timeout_1222": lock_timeout_err is not None and "1222" in lock_timeout_err,
        "error": lock_timeout_err,
    }

    report["part_a_current_source_rcsi_off_snapshot_off"] = rc_results

    # ------------------------------------------------------------------
    # Enable ALLOW_SNAPSHOT_ISOLATION + RCSI ONLY on disposable BENCH_TEST for Parts B & C
    # ------------------------------------------------------------------
    admin = _open_bench_writer(settings, autocommit=True)
    try:
        ac = admin.cursor()
        ac.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET ALLOW_SNAPSHOT_ISOLATION ON;")
        ac.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;")
        ac.close()
    finally:
        admin.close()

    # ------------------------------------------------------------------
    # PART B: Late update beyond 300s lookback changing NO reconciled count or total (in-flight commit after watermark read)
    # ------------------------------------------------------------------
    new_status_b = _flip_status(new_status_a4)
    w_late = _open_bench_writer(settings, autocommit=False)
    try:
        ts_late = datetime.now(timezone.utc).replace(tzinfo=None) - timedelta(seconds=600)
        wc = w_late.cursor()
        wc.execute(
            "UPDATE sales.SalesOrder SET OrderStatus = ?, ModifiedAtUtc = ? WHERE SalesOrderID = ?;",
            new_status_b, ts_late, so_id,
        )
        wc.close()
        # Batch N runs while w_late is uncommitted -> succeeds, advances watermark to now
        b_n = orch.run_pipeline(trigger_source="Test")
        assert b_n.status == "Succeeded"
        # Now w_late commits AFTER watermark read, with ModifiedAtUtc 600s behind watermark!
        w_late.commit()
    finally:
        w_late.close()

    src_pre, dw_pre = _get_source_and_dw_order_status(settings, db_mgr, so_id)

    # Next normal incremental run (Batch N+1)
    b_inc1 = orch.run_pipeline(trigger_source="Test")
    src_inc1, dw_inc1 = _get_source_and_dw_order_status(settings, db_mgr, so_id)

    # Second normal incremental run (Batch N+2)
    b_inc2 = orch.run_pipeline(trigger_source="Test")
    src_inc2, dw_inc2 = _get_source_and_dw_order_status(settings, db_mgr, so_id)

    # --full-reload run (Batch N+3)
    b_full = orch.run_pipeline(trigger_source="Test", full_reload=True)
    src_full, dw_full = _get_source_and_dw_order_status(settings, db_mgr, so_id)

    report["part_b_late_update_beyond_300s_no_reconciled_change"] = {
        "sales_order_id": so_id,
        "lines_on_order": so_lines,
        "expected_new_status": new_status_b,
        "before_next_run": {"source_status": src_pre, "dw_statuses": dw_pre},
        "incremental_run_1": {
            "status": b_inc1.status,
            "recon_all_passed": b_inc1.reconciliation.all_passed if b_inc1.reconciliation else None,
            "fact_sales_updated": next(f.rows_updated for f in b_inc1.facts.facts if f.fact_name == "FactSales"),
            "source_status": src_inc1,
            "dw_statuses": dw_inc1,
            "silent_drift_persists": dw_inc1 != [src_inc1],
        },
        "incremental_run_2": {
            "status": b_inc2.status,
            "fact_sales_updated": next(f.rows_updated for f in b_inc2.facts.facts if f.fact_name == "FactSales"),
            "dw_statuses": dw_inc2,
            "silent_drift_persists": dw_inc2 != [src_inc2],
        },
        "full_reload_run": {
            "status": b_full.status,
            "fact_sales_updated": next(f.rows_updated for f in b_full.facts.facts if f.fact_name == "FactSales"),
            "source_status": src_full,
            "dw_statuses": dw_full,
            "corrected_by_full_reload": dw_full == [src_full],
        },
    }

    # ------------------------------------------------------------------
    # PART C: Write BETWEEN extraction queries under SNAPSHOT isolation
    # ------------------------------------------------------------------
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, snap_batch, snap_wms = orch.lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            with db_mgr.connect("source", allow_write=False, autocommit=True) as snap_src:
                sc = snap_src.cursor()
                sc.execute("SET TRANSACTION ISOLATION LEVEL SNAPSHOT;")
                sc.close()
                snap_src.autocommit = False

                with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_stg:
                    wm_by_key = {(w.source_schema, w.source_table): w for w in snap_wms}
                    snap_updates = []
                    injected_between = False
                    for spec in ALL_STAGING_TARGETS:
                        _, upds = orch.staging.extract_and_stage_target(
                            src_conn=snap_src, dw_conn=dw_stg, batch=snap_batch, spec=spec, wm_by_key=wm_by_key
                        )
                        snap_updates.extend(upds)
                        # Inject a committed SalesOrder + SalesOrderLine BETWEEN extraction queries!
                        if spec.staging_table == "[stg].[SalesOrderLine]" and not injected_between:
                            injected_between = True
                            w_mid = _open_bench_writer(settings, autocommit=False)
                            try:
                                _insert_reconciled_sales_order(
                                    w_mid,
                                    tag="SNAP-MID-EXT",
                                    modified_at_utc=datetime.now(timezone.utc).replace(tzinfo=None),
                                )
                                w_mid.commit()
                            finally:
                                w_mid.close()

                with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_pub:
                    orch.dimensions.load_all_dimensions(batch=snap_batch, dw_conn=dw_pub, commit=False)
                    orch.facts.load_all_facts(batch=snap_batch, dw_conn=dw_pub, ctl_conn=lock_conn, commit=False)
                    snap_recon = orch.reconciler.reconcile_batch(lock_conn, batch=snap_batch, src_conn=snap_src, dw_conn=dw_pub)
                    dw_pub.commit()
                snap_src.commit()

            snap_fin = orch.lifecycle.finalise_batch_atomically(
                batch=snap_batch,
                metrics=BatchMetrics(),
                watermark_updates=snap_updates,
            )
        finally:
            orch.lifecycle.release_lock(lock_conn)

    # Next normal run captures the mid-extraction write cleanly!
    b_after_snap = orch.run_pipeline(trigger_source="Test")
    report["part_c_write_between_extraction_queries_under_snapshot"] = {
        "injected_between_targets": injected_between,
        "snapshot_batch_status": snap_fin.status,
        "snapshot_recon_all_passed": snap_recon.all_passed,
        "snapshot_recon_checks_total": len(snap_recon.checks),
        "snapshot_recon_checks_failed": sum(1 for c in snap_recon.checks if not c.passed),
        "next_run_status": b_after_snap.status,
        "next_run_fact_sales_inserted": next(f.rows_inserted for f in b_after_snap.facts.facts if f.fact_name == "FactSales"),
    }

    # Clean TEST DW & Control DBs
    _reset_dw_and_control_test(db_mgr)

    out_path = REPO_ROOT / "08_Logs" / "phase11_concurrency_followup_results.json"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(report, indent=2, default=str), encoding="utf-8")
    print(json.dumps(report, indent=2, default=str))
    return report


if __name__ == "__main__":
    run_followup()
