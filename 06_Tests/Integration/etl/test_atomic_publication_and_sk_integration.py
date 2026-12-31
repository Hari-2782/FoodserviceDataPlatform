"""Live integration tests for Atomic DW Publication, Crash Recovery, Concurrent Reader Visibility, and SK Self-Heal.

Targets DE_FOOD_SOURCE_DEV (read-only) -> DE_FOOD_DW_TEST + DE_FOOD_CONTROL_TEST ONLY.
"""

from __future__ import annotations

import sys
from pathlib import Path

import pyodbc
import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.config import load_etl_settings
from src.etl.db import DatabaseConnectionManager, drain_cursor
from src.etl.exceptions import DataQualityError
from src.etl.extract.specs import ALL_STAGING_TARGETS
from src.etl.logging_config import configure_etl_logging
from src.etl.retry import extract_sql_error_code
from src.etl.runner import EtlOrchestrator


def _reset_test_dbs(db_mgr: DatabaseConnectionManager) -> None:
    with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
        cur = dw_conn.cursor()
        try:
            for fact in (
                "[dw].[FactDelivery]",
                "[dw].[FactInventoryTransaction]",
                "[dw].[FactSales]",
                "[dw].[FactPurchaseReceipt]",
                "[dw].[FactPurchase]",
            ):
                cur.execute(f"DELETE FROM {fact};")
                drain_cursor(cur)
            for dim, key_col in [
                ("[dw].[DimDistributionCentre]", "[DistributionCentreKey]"),
                ("[dw].[DimSupplier]", "[SupplierKey]"),
                ("[dw].[DimCarrier]", "[CarrierKey]"),
                ("[dw].[DimProduct]", "[ProductKey]"),
                ("[dw].[DimCustomer]", "[CustomerKey]"),
            ]:
                cur.execute(f"DELETE FROM {dim} WHERE {key_col} > 0;")
                drain_cursor(cur)
            for spec in ALL_STAGING_TARGETS:
                cur.execute(f"DELETE FROM {spec.staging_table};")
                drain_cursor(cur)
            dw_conn.commit()
        finally:
            cur.close()

    with db_mgr.connect("control", allow_write=True, autocommit=False) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute(
                """
                UPDATE [ctl].[Watermark]
                SET [LastWatermarkUtc] = NULL,
                    [LastSecondaryKey] = NULL,
                    [LastReconciledBatchID] = NULL,
                    [LookbackSeconds] = CASE WHEN [ExtractionStrategy] = 'COMPOSITE_TS_PK' THEN 300 ELSE 0 END,
                    [ModifiedAtUtc] = [CreatedAtUtc];
                """
            )
            drain_cursor(cur)
            cur.execute("DELETE FROM [ctl].[RejectQuarantine];")
            drain_cursor(cur)
            cur.execute("DELETE FROM [ctl].[DataQualityResult];")
            drain_cursor(cur)
            cur.execute("DELETE FROM [ctl].[BatchRun];")
            drain_cursor(cur)
            ctl_conn.commit()
        finally:
            cur.close()


def _count_dw_non_sentinel_rows(db_mgr: DatabaseConnectionManager) -> tuple[int, int]:
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw_conn:
        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SELECT
                    (SELECT COUNT(*) FROM [dw].[DimDistributionCentre] WHERE [DistributionCentreKey] > 0)
                  + (SELECT COUNT(*) FROM [dw].[DimSupplier] WHERE [SupplierKey] > 0)
                  + (SELECT COUNT(*) FROM [dw].[DimCarrier] WHERE [CarrierKey] > 0)
                  + (SELECT COUNT(*) FROM [dw].[DimProduct] WHERE [ProductKey] > 0)
                  + (SELECT COUNT(*) FROM [dw].[DimCustomer] WHERE [CustomerKey] > 0),
                    (SELECT COUNT(*) FROM [dw].[FactPurchase])
                  + (SELECT COUNT(*) FROM [dw].[FactPurchaseReceipt])
                  + (SELECT COUNT(*) FROM [dw].[FactSales])
                  + (SELECT COUNT(*) FROM [dw].[FactDelivery])
                  + (SELECT COUNT(*) FROM [dw].[FactInventoryTransaction]);
                """
            )
            r = cur.fetchone()
            return int(r[0]), int(r[1])
        finally:
            cur.close()


@pytest.fixture()
def atomic_env():
    settings = load_etl_settings(env="test", auth_mode="windows")
    db_mgr = DatabaseConnectionManager(settings)
    logger = configure_etl_logging(env="test", enable_file=False)
    orch = EtlOrchestrator(settings, db_mgr, logger)

    _reset_test_dbs(db_mgr)
    try:
        yield settings, db_mgr, orch
    finally:
        _reset_test_dbs(db_mgr)


def test_atomic_dw_rollback_on_dim_fact_and_reconciliation_failures(atomic_env):
    """Verify ZERO DW rows become visible and 0 watermarks advance on dim, fact, or recon failure."""
    _, db_mgr, orch = atomic_env

    # (a) Failure during/after dimension load
    with pytest.raises(RuntimeError, match="Simulated dim failure"):
        orch.run_pipeline(
            trigger_source="Test",
            after_dims_hook=lambda _b, _c: (_ for _ in ()).throw(RuntimeError("Simulated dim failure")),
        )
    assert _count_dw_non_sentinel_rows(db_mgr) == (0, 0)

    # (b) Failure during/after fact load
    with pytest.raises(RuntimeError, match="Simulated fact failure"):
        orch.run_pipeline(
            trigger_source="Test",
            after_facts_hook=lambda _b, _c: (_ for _ in ()).throw(RuntimeError("Simulated fact failure")),
        )
    assert _count_dw_non_sentinel_rows(db_mgr) == (0, 0)

    # (c) Failure during reconciliation (missing 1 staged SalesOrderLine) -> ENTIRE DW txn rolled back!
    def drop_one_stg_sales_line(batch_id: int) -> None:
        with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
            cur = dw_conn.cursor()
            try:
                cur.execute(
                    "DELETE TOP (1) FROM [stg].[SalesOrderLine] WHERE [BatchID] = ? AND [IsOrderDeleted] = 0 AND [IsLineDeleted] = 0;",
                    batch_id,
                )
                dw_conn.commit()
            finally:
                cur.close()

    with pytest.raises(DataQualityError, match="RECON_FACT_SALES_CNT"):
        orch.run_pipeline(trigger_source="Test", after_stage_hook=drop_one_stg_sales_line)

    # ZERO dimension rows and ZERO fact rows visible in DW!
    assert _count_dw_non_sentinel_rows(db_mgr) == (0, 0)

    # Control diagnostics persisted outside DW txn; 0 watermarks advanced; all 3 batches Failed
    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) FROM [ctl].[BatchRun] WHERE [Status] = 'Failed';")
            assert int(cur.fetchone()[0]) == 3
            cur.execute("SELECT COUNT(*) FROM [ctl].[Watermark] WHERE [LastReconciledBatchID] IS NOT NULL;")
            assert int(cur.fetchone()[0]) == 0
            cur.execute("SELECT COUNT(*) FROM [ctl].[DataQualityResult] WHERE [Passed] = 0 AND [RuleCode] = 'RECON_FACT_SALES_CNT';")
            assert int(cur.fetchone()[0]) == 1
        finally:
            cur.close()


def test_crash_after_dw_commit_before_control_finalisation_recovers_without_duplicates(atomic_env):
    """Crash after DW commit and before Control finalisation -> next normal run recovers cleanly with 0 duplicates."""
    _, db_mgr, orch = atomic_env

    with pytest.raises(RuntimeError, match="Crash after DW commit"):
        orch.run_pipeline(
            trigger_source="Test",
            after_dw_commit_hook=lambda _b: (_ for _ in ()).throw(RuntimeError("Crash after DW commit")),
        )

    # DW already has committed baseline rows, while Control Batch 1 is Failed and 0 watermarks advanced
    dims_cnt, facts_cnt = _count_dw_non_sentinel_rows(db_mgr)
    assert dims_cnt == 1134
    assert facts_cnt == 10859

    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) FROM [ctl].[Watermark] WHERE [LastReconciledBatchID] IS NOT NULL;")
            assert int(cur.fetchone()[0]) == 0
        finally:
            cur.close()

    # Next normal run recovers cleanly with ZERO duplicates and advances all 14 watermarks!
    res2 = orch.run_pipeline(trigger_source="Test")
    assert res2.status == "Succeeded"
    assert res2.finalisation is not None and res2.finalisation.watermarks_advanced == 14
    assert res2.dimensions is not None and res2.dimensions.total_inserted == 0
    assert res2.facts is not None and res2.facts.total_inserted == 0 and res2.facts.total_updated == 0
    assert _count_dw_non_sentinel_rows(db_mgr) == (1134, 10859)


def test_concurrent_reader_blocks_during_atomic_publication_without_rcsi(atomic_env):
    """From a second connection under default READ COMMITTED (RCSI=0), observe exact reader blocking."""
    _, db_mgr, orch = atomic_env
    observer = {"rcsi_on": None, "reader_blocked_code": None, "saw_dirty_rows": False}

    def probe_second_reader(_batch_id: int, _dw_pub_conn) -> None:
        with db_mgr.connect("dw", allow_write=False, autocommit=True) as reader_conn:
            cur = reader_conn.cursor()
            try:
                cur.execute("SELECT is_read_committed_snapshot_on FROM sys.databases WHERE name = DB_NAME();")
                observer["rcsi_on"] = int(cur.fetchone()[0])
                cur.execute("SET LOCK_TIMEOUT 1000;")
                try:
                    cur.execute("SELECT COUNT(*) FROM [dw].[FactSales];")
                    cnt = int(cur.fetchone()[0])
                    if cnt > 0:
                        observer["saw_dirty_rows"] = True
                except pyodbc.Error as exc:
                    observer["reader_blocked_code"] = extract_sql_error_code(exc)
            finally:
                cur.close()

    res = orch.run_pipeline(trigger_source="Test", after_facts_hook=probe_second_reader)
    assert res.status == "Succeeded"
    assert observer["rcsi_on"] == 0  # RCSI NOT enabled
    assert observer["saw_dirty_rows"] is False  # Never sees uncommitted rows
    assert observer["reader_blocked_code"] == 1222  # Lock request time out period exceeded (reader waits until commit)

    # After commit, a fresh reader immediately sees all 2,607 FactSales rows
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as after_conn:
        cur = after_conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) FROM [dw].[FactSales];")
            assert int(cur.fetchone()[0]) == 2607
        finally:
            cur.close()


def test_surrogate_key_change_detection_and_unreextracted_minus_one_key(atomic_env):
    """Test SK change detection on all 4 mutable facts + prove unre-extracted -1 key persists."""
    _, db_mgr, orch = atomic_env

    # Batch 1: clean baseline load
    res1 = orch.run_pipeline(trigger_source="Test")
    assert res1.batch_id is not None and res1.status == "Succeeded"

    # Case A: Set 1 row per mutable fact to -1 Unknown key (keeping RowHash identical!) and reload same batch
    with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
        cur = dw_conn.cursor()
        try:
            cur.execute("UPDATE TOP (1) [dw].[FactPurchase] SET [SupplierKey] = -1;")
            cur.execute("UPDATE TOP (1) [dw].[FactPurchaseReceipt] SET [SupplierKey] = -1;")
            cur.execute("UPDATE TOP (1) [dw].[FactSales] SET [CustomerKey] = -1;")
            cur.execute("UPDATE TOP (1) [dw].[FactDelivery] SET [CarrierKey] = -1;")
            dw_conn.commit()
        finally:
            cur.close()

    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        b1 = orch.repo.get_batch_run(ctl_conn, res1.batch_id)
        assert b1 is not None

    reload_sum = orch.facts.load_all_facts(batch=b1)
    by_fact = {m.fact_name: m for m in reload_sum.facts}
    assert by_fact["FactPurchase"].rows_updated == 1
    assert by_fact["FactPurchaseReceipt"].rows_updated == 1
    assert by_fact["FactSales"].rows_updated == 1
    assert by_fact["FactDelivery"].rows_updated == 1
    assert by_fact["FactInventoryTransaction"].rows_updated == 0

    # Case B: -1 key on a historical FactSales row whose source row is NOT re-extracted (zero-lookback incremental)
    with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
        cur = dw_conn.cursor()
        try:
            cur.execute("UPDATE TOP (1) [dw].[FactSales] SET [CustomerKey] = -1;")
            dw_conn.commit()
        finally:
            cur.close()

    # Set LookbackSeconds = 0 on SalesOrder/SalesOrderLine so 0 rows re-extract on Batch 2
    with db_mgr.connect("control", allow_write=True, autocommit=False) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("UPDATE [ctl].[Watermark] SET [LookbackSeconds] = 0 WHERE [SourceSchema] = 'sales';")
            ctl_conn.commit()
        finally:
            cur.close()

    res2 = orch.run_pipeline(trigger_source="Test")
    assert res2.status == "Succeeded"

    # Confirm the -1 key STILL remains -1 because the source SalesOrderLine was not re-extracted!
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw_conn:
        cur = dw_conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) FROM [dw].[FactSales] WHERE [CustomerKey] = -1;")
            assert int(cur.fetchone()[0]) == 1
        finally:
            cur.close()


def test_real_process_kill_after_dw_commit_before_control_finalisation(atomic_env):
    """Spawn a real child Python process and hard-kill it (os._exit(137)) right after DW commit.

    Verifies:
      - DW holds committed baseline ('DW published, control finalisation pending').
      - Control BatchRun stays orphaned in Status='Running' with 0/14 watermarks advanced.
      - Next normal run (without abandon_stale) refuses with ConcurrencyLockError.
      - Manual operator recovery (abandon_stale=True) marks orphan Failed (54001),
        recovers with 0 duplicates, 0 unnecessary inserts/updates, and advances 14/14 watermarks.
    """
    import subprocess
    from src.etl.exceptions import ConcurrencyLockError

    _, db_mgr, orch = atomic_env

    child_code = (
        "import os, sys\n"
        f"sys.path.insert(0, r'{ETL_PYTHON_ROOT}')\n"
        "from src.etl.config import load_etl_settings\n"
        "from src.etl.db import DatabaseConnectionManager\n"
        "from src.etl.logging_config import configure_etl_logging\n"
        "from src.etl.runner import EtlOrchestrator\n"
        "s = load_etl_settings(env='test', auth_mode='windows')\n"
        "o = EtlOrchestrator(s, DatabaseConnectionManager(s), configure_etl_logging(env='test', enable_file=False))\n"
        "o.run_pipeline(trigger_source='Test', after_dw_commit_hook=lambda _b: os._exit(137))\n"
    )
    proc = subprocess.run(
        [sys.executable, "-c", child_code],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 137

    # 1. DW already has committed baseline; Control has orphaned Running batch and 0 advanced watermarks
    assert _count_dw_non_sentinel_rows(db_mgr) == (1134, 10859)
    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("SELECT TOP 1 [BatchID], [Status], [EndedAtUtc] FROM [ctl].[BatchRun] ORDER BY [BatchID] DESC;")
            orphan_id, orphan_status, orphan_ended = cur.fetchone()
            assert orphan_status == "Running" and orphan_ended is None
            cur.execute("SELECT COUNT(*) FROM [ctl].[Watermark] WHERE [LastReconciledBatchID] IS NOT NULL;")
            assert int(cur.fetchone()[0]) == 0
        finally:
            cur.close()

    # 2. Next normal run (no abandon_stale) MUST refuse to auto-abandon
    with pytest.raises(ConcurrencyLockError, match="Stale Running batch"):
        orch.run_pipeline(trigger_source="Test", abandon_stale=False)

    # 3. Manual operator recovery (abandon_stale=True, matching run_etl.py --abandon-stale) marks orphan Failed (54001) and recovers cleanly
    rec = orch.run_pipeline(trigger_source="Manual", abandon_stale=True)
    assert rec.status == "Succeeded"
    assert rec.finalisation is not None and rec.finalisation.watermarks_advanced == 14
    assert rec.dimensions is not None and rec.dimensions.total_inserted == 0
    assert rec.facts is not None and rec.facts.total_inserted == 0 and rec.facts.total_updated == 0
    assert _count_dw_non_sentinel_rows(db_mgr) == (1134, 10859)

    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        cur = ctl_conn.cursor()
        try:
            cur.execute("SELECT [Status], [ErrorCode] FROM [ctl].[BatchRun] WHERE [BatchID] = ?;", orphan_id)
            st, ec = cur.fetchone()
            assert st == "Failed" and int(ec) == 54001
        finally:
            cur.close()


def test_scd2_historical_facts_keep_v1_surrogate_key_and_zero_unnecessary_updates(atomic_env):
    """Create a new SCD2 DimProduct version dated after all 2026 OrderDates, reload facts, verify v1 key preserved."""
    from datetime import datetime
    from decimal import Decimal
    from src.etl.extract.hashing import compute_row_hash

    _, db_mgr, orch = atomic_env

    # Batch 1 baseline load
    res1 = orch.run_pipeline(trigger_source="Test")
    assert res1.batch_id is not None and res1.status == "Succeeded"

    # Pick a Product referenced by FactSales and create a v2 SCD2 version effective 2027-01-01 (after all 2026 OrderDates)
    with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SELECT TOP 1
                    p.[ProductKey], p.[ProductCode], p.[ProductName], p.[CategoryCode], p.[CategoryName],
                    p.[ParentCategoryCode], p.[ParentCategoryName], p.[PrimarySupplierCode], p.[PrimarySupplierName],
                    p.[UnitOfMeasure], p.[UnitCost], p.[UnitPrice], p.[IsPerishable], p.[IsActive]
                FROM [dw].[DimProduct] AS p
                INNER JOIN [dw].[FactSales] AS fs ON fs.[ProductKey] = p.[ProductKey]
                WHERE p.[ProductKey] > 0 AND p.[IsCurrent] = 1
                ORDER BY p.[ProductKey] ASC;
                """
            )
            r = cur.fetchone()
            v1_key = int(r[0])
            prod_code = str(r[1])
            new_price = Decimal(r[11]) + Decimal("9.0000")
            v2_hash = compute_row_hash(list(r[1:11]) + [new_price, r[12], r[13]])
            cutoff_utc = datetime(2027, 1, 1, 0, 0, 0)

            # Expire v1 at 2027-01-01 and insert v2 [2027-01-01, 9999-12-31)
            cur.execute(
                "UPDATE [dw].[DimProduct] SET [EffectiveToUtc] = ?, [IsCurrent] = 0 WHERE [ProductKey] = ?;",
                cutoff_utc,
                v1_key,
            )
            cur.execute(
                """
                INSERT INTO [dw].[DimProduct]
                (
                    [ProductCode], [ProductName], [CategoryCode], [CategoryName],
                    [ParentCategoryCode], [ParentCategoryName], [PrimarySupplierCode], [PrimarySupplierName],
                    [UnitOfMeasure], [UnitCost], [UnitPrice], [IsPerishable], [IsActive],
                    [RowHash], [EffectiveFromUtc], [EffectiveToUtc], [IsCurrent], [IsInferred], [LastSeenBatchID]
                )
                OUTPUT INSERTED.[ProductKey]
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '9999-12-31T23:59:59.999', 1, 0, ?);
                """,
                prod_code, r[2], r[3], r[4], r[5], r[6], r[7], r[8], r[9], r[10], new_price, r[12], r[13],
                v2_hash, cutoff_utc, res1.batch_id,
            )
            v2_key = int(cur.fetchone()[0])
            assert v2_key != v1_key

            cur.execute("SELECT COUNT(*) FROM [dw].[FactSales] WHERE [ProductKey] = ?;", v1_key)
            before_sales_v1_cnt = int(cur.fetchone()[0])
            assert before_sales_v1_cnt > 0
            dw_conn.commit()
        finally:
            cur.close()

    # Reload facts for Batch 1 (all OrderDates are in 2026 < 2027-01-01)
    with db_mgr.connect("control", allow_write=False, autocommit=True) as ctl_conn:
        b1 = orch.repo.get_batch_run(ctl_conn, res1.batch_id)
        assert b1 is not None

    reload_sum = orch.facts.load_all_facts(batch=b1)
    assert reload_sum.total_inserted == 0
    assert reload_sum.total_updated == 0

    with db_mgr.connect("dw", allow_write=False, autocommit=True) as dw_conn:
        cur = dw_conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) FROM [dw].[FactSales] WHERE [ProductKey] = ?;", v1_key)
            assert int(cur.fetchone()[0]) == before_sales_v1_cnt
            cur.execute("SELECT COUNT(*) FROM [dw].[FactSales] WHERE [ProductKey] = ?;", v2_key)
            assert int(cur.fetchone()[0]) == 0
        finally:
            cur.close()
