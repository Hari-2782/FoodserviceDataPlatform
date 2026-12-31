"""Phase 11 Step 2: source SNAPSHOT transaction failure tests (disposable BENCH_TEST only).

Injects three independent failures while use_source_snapshot_isolation=True (in-memory, TEST env only):
  A. extraction failure after the source snapshot transaction has started
  B. fact-load failure during shared DW publication (after dim+fact writes, before commit)
  C. reconciliation failure before DW publication commits

For each, asserts (independent baselines, not log messages):
  1. source snapshot connection closed + no active snapshot transactions server-wide
  2. DW publication rolled back  3. no DW changes visible (count+checksum of every dw.* table)
  4. batch Failed  5. no watermark advanced (full ctl.Watermark rows identical)
  6. control diagnostics available  7. next normal run succeeds  8. no duplicate rows.

Writes ONLY to DE_FOOD_SOURCE_BENCH_TEST, DE_FOOD_DW_TEST, DE_FOOD_CONTROL_TEST.
"""

from __future__ import annotations

import json
import sys
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

import pyodbc

REPO_ROOT = Path(__file__).resolve().parents[2]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
for p in (ETL_PYTHON_ROOT, Path(__file__).resolve().parent):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

from run_phase11_benchmarks import _open_bench_writer, _reset_dw_and_control_test
from run_phase11_snapshot_and_fullreload_validation import _make_bench_settings
from src.etl.config import load_etl_settings
from src.etl.db import DatabaseConnectionManager
from src.etl.exceptions import DataQualityError
from src.etl.logging_config import configure_etl_logging
from src.etl.runner import EtlOrchestrator

PERSISTENT_DBS = (
    "DE_FOOD_SOURCE", "DE_FOOD_SOURCE_DEV", "DE_FOOD_DW", "DE_FOOD_CONTROL",
    "DE_FOOD_DW_TEST", "DE_FOOD_CONTROL_TEST", "DE_FOOD_SOURCE_DEV_OLD_20ROW",
)


def persistent_isolation_state(settings) -> dict[str, tuple]:
    conn = _open_bench_writer(settings, autocommit=True)
    try:
        cur = conn.cursor()
        names = ",".join(f"'{n}'" for n in PERSISTENT_DBS)
        cur.execute(
            f"SELECT name, is_read_committed_snapshot_on, snapshot_isolation_state, state_desc "
            f"FROM sys.databases WHERE name IN ({names}) ORDER BY name;"
        )
        out = {str(r[0]): (int(r[1]), int(r[2]), str(r[3])) for r in cur.fetchall()}
        cur.close()
        return out
    finally:
        conn.close()


def active_snapshot_txn_count(settings, *, session_id: int | None = None) -> int:
    conn = _open_bench_writer(settings, autocommit=True)
    try:
        cur = conn.cursor()
        if session_id is not None:
            cur.execute(
                "SELECT COUNT(*) "
                "FROM sys.dm_tran_active_snapshot_database_transactions AS s "
                "JOIN sys.dm_exec_sessions AS es ON es.session_id = s.session_id "
                "WHERE es.database_id = DB_ID('DE_FOOD_SOURCE_BENCH_TEST') "
                "  AND s.is_snapshot = 1 "
                "  AND s.session_id = ?;",
                session_id,
            )
        else:
            cur.execute(
                "SELECT COUNT(*) "
                "FROM sys.dm_tran_active_snapshot_database_transactions AS s "
                "JOIN sys.dm_exec_sessions AS es ON es.session_id = s.session_id "
                "WHERE es.database_id = DB_ID('DE_FOOD_SOURCE_BENCH_TEST') "
                "  AND s.is_snapshot = 1;"
            )
        n = int(cur.fetchone()[0])
        cur.close()
        return n
    finally:
        conn.close()


def _table_columns_excluding(cur, schema: str, table: str, exclude: set[str]) -> list[str]:
    cur.execute(
        "SELECT c.name FROM sys.columns c "
        "JOIN sys.tables t ON t.object_id = c.object_id "
        "JOIN sys.schemas s ON s.schema_id = t.schema_id "
        "WHERE s.name = ? AND t.name = ? ORDER BY c.column_id;",
        schema,
        table,
    )
    return [str(r[0]) for r in cur.fetchall() if str(r[0]) not in exclude]


def dw_state(db_mgr) -> dict[str, tuple[int, int | None]]:
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as c:
        cur = c.cursor()
        cur.execute(
            "SELECT t.name FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id "
            "WHERE s.name = 'dw' ORDER BY t.name;"
        )
        names = [str(r[0]) for r in cur.fetchall()]
        out: dict[str, tuple[int, int | None]] = {}
        for n in names:
            cur.execute(f"SELECT COUNT_BIG(*), CHECKSUM_AGG(BINARY_CHECKSUM(*)) FROM [dw].[{n}];")
            r = cur.fetchone()
            out[n] = (int(r[0]), None if r[1] is None else int(r[1]))
        cur.close()
        return out


def dw_business_checksums(db_mgr, tables: list[str]) -> dict[str, int | None]:
    """Compute checksums excluding only SCD1 touch column LastSeenBatchID (if present)."""
    out: dict[str, int | None] = {}
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as c:
        cur = c.cursor()
        for n in tables:
            cols = _table_columns_excluding(cur, "dw", n, {"LastSeenBatchID"})
            col_list = ", ".join(f"[{col}]" for col in cols)
            cur.execute(f"SELECT CHECKSUM_AGG(BINARY_CHECKSUM({col_list})) FROM [dw].[{n}];")
            val = cur.fetchone()[0]
            out[n] = None if val is None else int(val)
        cur.close()
    return out


def dup_counts(db_mgr) -> dict[str, int]:
    checks = {
        "FactPurchase_dup_PurchaseOrderLineID": (
            "SELECT COUNT(*) FROM (SELECT PurchaseOrderLineID FROM dw.FactPurchase "
            "GROUP BY PurchaseOrderLineID HAVING COUNT(*) > 1) x;"
        ),
        "FactPurchaseReceipt_dup_PurchaseReceiptLineID": (
            "SELECT COUNT(*) FROM (SELECT PurchaseReceiptLineID FROM dw.FactPurchaseReceipt "
            "GROUP BY PurchaseReceiptLineID HAVING COUNT(*) > 1) x;"
        ),
        "FactSales_dup_SalesOrderLineID": (
            "SELECT COUNT(*) FROM (SELECT SalesOrderLineID FROM dw.FactSales "
            "GROUP BY SalesOrderLineID HAVING COUNT(*) > 1) x;"
        ),
        "FactInventoryTransaction_dup_InventoryTransactionID": (
            "SELECT COUNT(*) FROM (SELECT InventoryTransactionID FROM dw.FactInventoryTransaction "
            "GROUP BY InventoryTransactionID HAVING COUNT(*) > 1) x;"
        ),
        "FactDelivery_dup_DeliveryLineID": (
            "SELECT COUNT(*) FROM (SELECT DeliveryLineID FROM dw.FactDelivery "
            "GROUP BY DeliveryLineID HAVING COUNT(*) > 1) x;"
        ),
        "DimDistributionCentre_dup_CentreCode": (
            "SELECT COUNT(*) FROM (SELECT CentreCode FROM dw.DimDistributionCentre "
            "WHERE DistributionCentreKey > 0 GROUP BY CentreCode HAVING COUNT(*) > 1) x;"
        ),
        "DimSupplier_dup_SupplierCode": (
            "SELECT COUNT(*) FROM (SELECT SupplierCode FROM dw.DimSupplier "
            "WHERE SupplierKey > 0 GROUP BY SupplierCode HAVING COUNT(*) > 1) x;"
        ),
        "DimCarrier_dup_CarrierCode": (
            "SELECT COUNT(*) FROM (SELECT CarrierCode FROM dw.DimCarrier "
            "WHERE CarrierKey > 0 GROUP BY CarrierCode HAVING COUNT(*) > 1) x;"
        ),
        "DimProduct_dup_current": (
            "SELECT COUNT(*) FROM (SELECT ProductCode FROM dw.DimProduct "
            "WHERE IsCurrent = 1 GROUP BY ProductCode HAVING COUNT(*) > 1) x;"
        ),
        "DimCustomer_dup_current": (
            "SELECT COUNT(*) FROM (SELECT CustomerCode FROM dw.DimCustomer "
            "WHERE IsCurrent = 1 GROUP BY CustomerCode HAVING COUNT(*) > 1) x;"
        ),
    }
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as c:
        cur = c.cursor()
        res = {}
        for key, sql in checks.items():
            cur.execute(sql)
            res[key] = int(cur.fetchone()[0])
        cur.close()
        return res


def control_watermarks(db_mgr) -> list[tuple]:
    with db_mgr.connect("control", allow_write=False, autocommit=True) as c:
        cur = c.cursor()
        cur.execute("SELECT * FROM ctl.Watermark ORDER BY 1;")
        rows = [tuple(str(v) for v in r) for r in cur.fetchall()]
        cur.close()
        return rows


def control_max_batch(db_mgr) -> int:
    with db_mgr.connect("control", allow_write=False, autocommit=True) as c:
        cur = c.cursor()
        cur.execute("SELECT ISNULL(MAX(BatchID), 0) FROM ctl.BatchRun;")
        v = int(cur.fetchone()[0])
        cur.close()
        return v


def batch_info(db_mgr, batch_id_gt: int) -> dict[str, Any]:
    with db_mgr.connect("control", allow_write=False, autocommit=True) as c:
        cur = c.cursor()
        cur.execute(
            "SELECT BatchID, Status, ErrorCode, ErrorMessage FROM ctl.BatchRun WHERE BatchID > ? ORDER BY BatchID;",
            batch_id_gt,
        )
        rows = cur.fetchall()
        assert len(rows) == 1, f"expected exactly 1 new BatchRun, found {len(rows)}"
        bid, status, code, msg = rows[0]
        cur.execute("SELECT COUNT(*) FROM ctl.DataQualityResult WHERE BatchID = ?;", int(bid))
        dq = int(cur.fetchone()[0])
        cur.execute("SELECT COUNT(*) FROM ctl.BatchRun WHERE Status = 'Running';")
        running = int(cur.fetchone()[0])
        cur.close()
        return {
            "batch_id": int(bid), "status": str(status), "error_code": None if code is None else int(code),
            "error_message": None if msg is None else str(msg)[:300], "dq_result_rows": dq, "running_batches": running,
        }


class SourceConnTracker:
    """Wrap db_mgr.connect to record every source connection and its SPID so closure can be proven."""

    def __init__(self, db_mgr) -> None:
        self.db_mgr = db_mgr
        self.source_conns: list[pyodbc.Connection] = []
        self.source_spids: list[int] = []
        self._orig = db_mgr.connect

    def __enter__(self):
        tracker = self
        orig = self._orig

        @contextmanager
        def tracking(role, **kw):
            with orig(role, **kw) as conn:
                if role == "source":
                    tracker.source_conns.append(conn)
                    spid_cur = conn.cursor()
                    try:
                        spid_cur.execute("SELECT CAST(@@SPID AS INT);")
                        tracker.source_spids.append(int(spid_cur.fetchone()[0]))
                    finally:
                        spid_cur.close()
                yield conn

        self.db_mgr.connect = tracking
        return self

    def __exit__(self, *exc):
        self.db_mgr.connect = self._orig

    def all_closed(self) -> bool:
        for c in self.source_conns:
            try:
                c.cursor()
                return False
            except pyodbc.ProgrammingError as exc:
                if "closed" in str(exc).lower():
                    continue
                raise
        return True


def run_scenario(name, settings, db_mgr, orch, install: Callable[[dict], Callable[[], None]]) -> dict[str, Any]:
    base_dw = dw_state(db_mgr)
    base_biz_cs = dw_business_checksums(db_mgr, sorted(base_dw.keys()))
    base_wm = control_watermarks(db_mgr)
    base_batch = control_max_batch(db_mgr)
    base_iso = persistent_isolation_state(settings)
    probe: dict[str, Any] = {"snapshot_txns_at_injection": None, "tracked_spid": None}
    restore = install(probe)

    exc_info = None
    with SourceConnTracker(db_mgr) as tr:
        probe["get_spid"] = lambda: tr.source_spids[-1] if tr.source_spids else None
        try:
            orch.run_pipeline(trigger_source="Test")
        except Exception as exc:  # noqa: BLE001
            exc_info = f"{type(exc).__name__}: {str(exc)[:200]}"
        finally:
            restore()
        closed = tr.all_closed()
        n_src = len(tr.source_conns)
        tracked_spids = list(tr.source_spids)

    assert exc_info is not None, f"[{name}] injected failure did not surface"
    assert "INJECTED" in exc_info, f"[{name}] unexpected non-injected exception: {exc_info}"
    assert probe["snapshot_txns_at_injection"] is not None and probe["snapshot_txns_at_injection"] >= 1, \
        f"[{name}] source snapshot transaction was not active at injection on DE_FOOD_SOURCE_BENCH_TEST"
    assert n_src >= 1 and closed, f"[{name}] source connection(s) not closed (tracked={n_src})"
    snap_after_db = active_snapshot_txn_count(settings)
    snap_after_spid = (
        active_snapshot_txn_count(settings, session_id=tracked_spids[-1]) if tracked_spids else 0
    )
    assert snap_after_db == 0 and snap_after_spid == 0, (
        f"[{name}] active snapshot transactions remain on DE_FOOD_SOURCE_BENCH_TEST: "
        f"db={snap_after_db}, spid={snap_after_spid}"
    )

    after_dw = dw_state(db_mgr)
    assert after_dw == base_dw, f"[{name}] DW changed after failure: " + str(
        {k: (base_dw[k], after_dw.get(k)) for k in base_dw if base_dw[k] != after_dw.get(k)})
    after_wm = control_watermarks(db_mgr)
    assert after_wm == base_wm, f"[{name}] watermarks changed after failure"
    info = batch_info(db_mgr, base_batch)
    assert info["status"] == "Failed", f"[{name}] batch status {info['status']}"
    assert info["error_message"], f"[{name}] no error message persisted"
    assert info["running_batches"] == 0, f"[{name}] Running batch left behind"
    if name == "A_extraction_failure":
        assert info["dq_result_rows"] == 0, f"[{name}] unexpected DQ rows written on extraction failure"
    else:
        assert info["dq_result_rows"] > 0, f"[{name}] control DQ diagnostics missing"

    # Subsequent normal run
    ok = orch.run_pipeline(trigger_source="Test")
    assert ok.status == "Succeeded", f"[{name}] recovery run status {ok.status}"
    rec_dw = dw_state(db_mgr)
    rec_biz_cs = dw_business_checksums(db_mgr, sorted(base_dw.keys()))
    counts_equal = {k: v[0] for k, v in rec_dw.items()} == {k: v[0] for k, v in base_dw.items()}
    assert counts_equal, f"[{name}] row counts differ after recovery: " + str(
        {k: (base_dw[k][0], rec_dw[k][0]) for k in base_dw if base_dw[k][0] != rec_dw[k][0]})
    diff_tables = sorted(k for k in base_dw if base_dw[k] != rec_dw.get(k))
    biz_diff_tables = sorted(k for k in base_biz_cs if base_biz_cs[k] != rec_biz_cs.get(k))
    assert biz_diff_tables == [], (
        f"[{name}] recovery business-column checksums changed unexpectedly (not just LastSeenBatchID): "
        f"{biz_diff_tables}"
    )
    dups = dup_counts(db_mgr)
    assert all(v == 0 for v in dups.values()), f"[{name}] duplicates: {dups}"
    rec_wm = control_watermarks(db_mgr)
    assert rec_wm != base_wm, f"[{name}] watermarks did not advance on recovery run"
    iso_after = persistent_isolation_state(settings)
    assert iso_after == base_iso, f"[{name}] persistent isolation settings changed"

    return {
        "scenario": name,
        "injected_exception": exc_info,
        "tracked_source_spids": tracked_spids,
        "snapshot_txns_active_at_injection": probe["snapshot_txns_at_injection"],
        "source_connections_tracked": n_src,
        "source_connections_all_closed": closed,
        "active_snapshot_txns_after_failure_db": snap_after_db,
        "active_snapshot_txns_after_failure_spid": snap_after_spid,
        "dw_unchanged_after_failure_tables_compared": len(base_dw),
        "watermarks_unchanged_after_failure": True,
        "failed_batch": info,
        "recovery_run_status": ok.status,
        "recovery_row_counts_equal_baseline": counts_equal,
        "recovery_checksums_equal_baseline": rec_dw == base_dw,
        "recovery_checksum_diff_tables": diff_tables,
        "recovery_business_checksums_equal_excluding_last_seen_batch_id": True,
        "duplicates": dups,
        "recovery_watermarks_advanced": True,
        "persistent_isolation_unchanged": True,
    }


def main() -> int:
    settings = _make_bench_settings(use_source_snapshot=True)
    assert settings.pipeline.use_source_snapshot_isolation is True
    assert settings.databases.source_database == "DE_FOOD_SOURCE_BENCH_TEST"
    db_mgr = DatabaseConnectionManager(settings)
    logger = configure_etl_logging(env="test", enable_file=False)
    orch = EtlOrchestrator(settings, db_mgr, logger)

    # Default config on disk must remain safe
    assert load_etl_settings(env="test").pipeline.use_source_snapshot_isolation is False

    report: dict[str, Any] = {"started_at_utc": datetime.now(timezone.utc).isoformat()}
    report["persistent_isolation_before"] = persistent_isolation_state(settings)

    try:
        # Enable SNAPSHOT only on the disposable database (identity verified in _open_bench_writer)
        admin = _open_bench_writer(settings, autocommit=True)
        try:
            c = admin.cursor()
            c.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET ALLOW_SNAPSHOT_ISOLATION ON;")
            c.close()
        finally:
            admin.close()

        _reset_dw_and_control_test(db_mgr)
        first = orch.run_pipeline(trigger_source="Test")
        assert first.status == "Succeeded"

        def _capture_snapshot_probe(probe: dict[str, Any]) -> None:
            spid = probe["get_spid"]() if "get_spid" in probe else None
            probe["tracked_spid"] = spid
            probe["snapshot_txns_at_injection"] = active_snapshot_txn_count(settings, session_id=spid)

        # ---- A: extraction failure after snapshot txn started ----
        def install_a(probe):
            orig = orch.staging.extract_and_stage_target

            def wrapped(*a, **kw):
                spec = kw.get("spec")
                if spec is not None and spec.staging_table == "[stg].[PurchaseOrderLine]":
                    _capture_snapshot_probe(probe)
                    raise RuntimeError("INJECTED extraction failure (snapshot txn active)")
                return orig(*a, **kw)

            orch.staging.extract_and_stage_target = wrapped
            return lambda: setattr(orch.staging, "extract_and_stage_target", orig)

        # ---- B: fact-load failure after dim + fact writes in shared DW txn ----
        def install_b(probe):
            orig = orch.facts.load_all_facts

            def wrapped(*a, **kw):
                orig(*a, **kw)  # facts written inside the uncommitted shared DW transaction
                _capture_snapshot_probe(probe)
                raise RuntimeError("INJECTED fact-load failure (facts written, DW txn uncommitted)")

            orch.facts.load_all_facts = wrapped
            return lambda: setattr(orch.facts, "load_all_facts", orig)

        # ---- C: reconciliation failure before DW commit ----
        def install_c(probe):
            orig = orch.reconciler.reconcile_batch

            def wrapped(*a, **kw):
                orig(*a, **kw)  # real reconciliation runs on the snapshot connection
                _capture_snapshot_probe(probe)
                raise DataQualityError("INJECTED reconciliation failure before DW commit")

            orch.reconciler.reconcile_batch = wrapped
            return lambda: setattr(orch.reconciler, "reconcile_batch", orig)

        results = []
        for nm, inst in (("A_extraction_failure", install_a), ("B_fact_load_failure", install_b), ("C_reconciliation_failure", install_c)):
            results.append(run_scenario(nm, settings, db_mgr, orch, inst))
        report["scenarios"] = results
    finally:
        # Always restore TEST DW/Control and disable SNAPSHOT on disposable BENCH_TEST
        try:
            _reset_dw_and_control_test(db_mgr)
        except Exception:
            pass
        try:
            admin_cleanup = _open_bench_writer(settings, autocommit=True)
            try:
                cc = admin_cleanup.cursor()
                cc.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET ALLOW_SNAPSHOT_ISOLATION OFF;")
                cc.close()
            finally:
                admin_cleanup.close()
        except Exception:
            pass

    report["persistent_isolation_after"] = persistent_isolation_state(settings)
    assert report["persistent_isolation_after"] == report["persistent_isolation_before"]

    out = REPO_ROOT / "08_Logs" / "phase11_snapshot_failure_results.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, indent=2, default=str), encoding="utf-8")
    print("RESULT_JSON_START")
    print(json.dumps(report, indent=2, default=str))
    print("RESULT_JSON_END")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
