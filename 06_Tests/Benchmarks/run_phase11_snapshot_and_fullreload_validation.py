"""Phase 11 Validation: Source SNAPSHOT Flag, Nightly --full-reload (1x/10x + SCD2), Soft vs Hard Deletes.

Writes ONLY to disposable DE_FOOD_SOURCE_BENCH_TEST, DE_FOOD_DW_TEST, and DE_FOOD_CONTROL_TEST.
NEVER modifies DE_FOOD_SOURCE, DE_FOOD_SOURCE_DEV, DE_FOOD_DW, or DE_FOOD_CONTROL.
"""

from __future__ import annotations

import json
import sys
import time
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from run_phase11_benchmarks import (
    _get_dw_log_usage,
    _insert_reconciled_sales_order,
    _open_bench_writer,
    _reset_dw_and_control_test,
    _scale_bench_source_to_10x,
)
from src.etl.config import EtlPipelineConfig, EtlSettings, load_etl_settings
from src.etl.db import DatabaseConnectionManager
from src.etl.exceptions import DataQualityError
from src.etl.logging_config import configure_etl_logging
from src.etl.runner import EtlOrchestrator


def _make_bench_settings(*, use_source_snapshot: bool) -> EtlSettings:
    base = load_etl_settings(env="test", auth_mode="windows")
    raw = base.pipeline.model_dump()
    raw["environments"]["test"]["source_database"] = "DE_FOOD_SOURCE_BENCH_TEST"
    raw["use_source_snapshot_isolation"] = use_source_snapshot
    settings = EtlSettings(env="test", auth_mode="windows", pipeline=EtlPipelineConfig.model_validate(raw))
    assert settings.databases.source_database == "DE_FOOD_SOURCE_BENCH_TEST"
    assert settings.pipeline.use_source_snapshot_isolation is use_source_snapshot
    return settings


def _pick_two_orders_for_header_and_line_update(settings: EtlSettings) -> tuple[int, int, int]:
    conn = _open_bench_writer(settings, autocommit=True)
    try:
        cur = conn.cursor()
        cur.execute(
            """
            SELECT TOP 2 so.SalesOrderID, MIN(sol.SalesOrderLineID) AS first_line_id
            FROM sales.SalesOrder so
            JOIN sales.SalesOrderLine sol ON sol.SalesOrderID = so.SalesOrderID
            WHERE so.IsDeleted = 0 AND sol.IsDeleted = 0
            GROUP BY so.SalesOrderID
            ORDER BY so.SalesOrderID ASC;
            """
        )
        rows = cur.fetchall()
        cur.close()
        return int(rows[0][0]), int(rows[1][0]), int(rows[1][1])
    finally:
        conn.close()


def _apply_header_and_line_updates(
    settings: EtlSettings,
    *,
    header_order_id: int,
    line_order_id: int,
    line_id: int,
    tax_bump: Decimal,
    qty_bump: Decimal,
) -> dict[str, Any]:
    """Apply a reconciled header update on order A and a reconciled line+header update on order B."""
    now_utc = datetime.now(timezone.utc).replace(tzinfo=None)
    conn = _open_bench_writer(settings, autocommit=False)
    try:
        cur = conn.cursor()
        # 1. Header update on order A (TaxTotalAmount + OrderTotalAmount)
        cur.execute(
            """
            UPDATE sales.SalesOrder
            SET TaxTotalAmount = TaxTotalAmount + ?,
                OrderTotalAmount = OrderTotalAmount + ?,
                ModifiedAtUtc = ?
            WHERE SalesOrderID = ?;
            """,
            tax_bump, tax_bump, now_utc, header_order_id,
        )
        # 2. Line update on order B (OrderedQuantity += qty_bump) + recalculate order B SubTotal/OrderTotal
        cur.execute(
            """
            SELECT UnitPrice, DiscountRate
            FROM sales.SalesOrderLine
            WHERE SalesOrderLineID = ?;
            """,
            line_id,
        )
        unit_price, disc_rate = cur.fetchone()
        delta_net = (Decimal(str(qty_bump)) * Decimal(str(unit_price))).quantize(Decimal("0.0001"))
        delta_disc = (delta_net * Decimal(str(disc_rate))).quantize(Decimal("0.0001"))
        delta_sub = delta_net - delta_disc

        cur.execute(
            """
            UPDATE sales.SalesOrderLine
            SET OrderedQuantity = OrderedQuantity + ?,
                DiscountAmount = DiscountAmount + ?,
                ModifiedAtUtc = ?
            WHERE SalesOrderLineID = ?;
            """,
            qty_bump, delta_disc, now_utc, line_id,
        )
        cur.execute(
            """
            UPDATE sales.SalesOrder
            SET SubTotalAmount = SubTotalAmount + ?,
                DiscountTotalAmount = DiscountTotalAmount + ?,
                OrderTotalAmount = OrderTotalAmount + ?,
                ModifiedAtUtc = ?
            WHERE SalesOrderID = ?;
            """,
            delta_sub, delta_disc, delta_sub, now_utc, line_order_id,
        )
        cur.close()
        conn.commit()
        return {
            "header_order_id": header_order_id,
            "tax_bump": str(tax_bump),
            "line_order_id": line_order_id,
            "line_id": line_id,
            "qty_bump": str(qty_bump),
            "delta_sub": str(delta_sub),
        }
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def _run_mid_extract_header_and_line_test(
    settings: EtlSettings,
    db_mgr: DatabaseConnectionManager,
    logger,
    *,
    header_order_id: int,
    line_order_id: int,
    line_id: int,
    tax_bump: Decimal,
    qty_bump: Decimal,
) -> dict[str, Any]:
    orch = EtlOrchestrator(settings, db_mgr, logger)
    orig_extract = orch.staging.extract_and_stage_target
    injected = {"done": False, "details": None}

    def _wrapped(*args, **kwargs):
        res = orig_extract(*args, **kwargs)
        spec = kwargs.get("spec")
        if spec is not None and spec.staging_table == "[stg].[SalesOrderLine]" and not injected["done"]:
            injected["done"] = True
            injected["details"] = _apply_header_and_line_updates(
                settings,
                header_order_id=header_order_id,
                line_order_id=line_order_id,
                line_id=line_id,
                tax_bump=tax_bump,
                qty_bump=qty_bump,
            )
        return res

    orch.staging.extract_and_stage_target = _wrapped  # type: ignore[method-assign]
    out: dict[str, Any] = {
        "use_source_snapshot_isolation": settings.pipeline.use_source_snapshot_isolation,
    }
    try:
        try:
            r1 = orch.run_pipeline(trigger_source="Test")
            out["mid_extract_batch_status"] = r1.status
            out["mid_extract_recon_passed"] = r1.reconciliation.all_passed if r1.reconciliation else None
            out["mid_extract_facts_updated"] = r1.facts.total_updated if r1.facts else 0
        except DataQualityError as exc:
            out["mid_extract_batch_status"] = "Failed_Reconciliation"
            out["mid_extract_recon_passed"] = False
            out["mid_extract_error"] = str(exc)
    finally:
        orch.staging.extract_and_stage_target = orig_extract  # type: ignore[method-assign]

    out["injected_updates"] = injected["details"]

    # Next normal run should capture both header + line updates cleanly
    r2 = orch.run_pipeline(trigger_source="Test")
    out["next_run_status"] = r2.status
    out["next_run_fact_sales_updated"] = next(f.rows_updated for f in r2.facts.facts if f.fact_name == "FactSales")
    return out


def main() -> int:
    logger = configure_etl_logging(env="test", enable_file=False)
    report: dict[str, Any] = {"started_at_utc": datetime.now(timezone.utc).isoformat()}

    # ------------------------------------------------------------------
    # PART 1: Header + Line updates between extraction queries — Flag OFF vs ON
    # ------------------------------------------------------------------
    settings_off = _make_bench_settings(use_source_snapshot=False)
    db_mgr_off = DatabaseConnectionManager(settings_off)
    _reset_dw_and_control_test(db_mgr_off)

    # Initial 1x load with flag OFF
    orch_off = EtlOrchestrator(settings_off, db_mgr_off, logger)
    b0 = orch_off.run_pipeline(trigger_source="Test")
    assert b0.status == "Succeeded"

    hdr_so_id, line_so_id, line_id = _pick_two_orders_for_header_and_line_update(settings_off)

    # 1A: Flag OFF (current default: RCSI=0, SNAPSHOT=OFF)
    report["part1_mid_extract_header_and_line_flag_off"] = _run_mid_extract_header_and_line_test(
        settings_off,
        db_mgr_off,
        logger,
        header_order_id=hdr_so_id,
        line_order_id=line_so_id,
        line_id=line_id,
        tax_bump=Decimal("10.0000"),
        qty_bump=Decimal("1.000"),
    )

    # Enable ALLOW_SNAPSHOT_ISOLATION ON ONLY on disposable DE_FOOD_SOURCE_BENCH_TEST
    admin = _open_bench_writer(settings_off, autocommit=True)
    try:
        ac = admin.cursor()
        ac.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET ALLOW_SNAPSHOT_ISOLATION ON;")
        ac.close()
    finally:
        admin.close()

    # 1B: Flag ON (use_source_snapshot_isolation = True via EtlOrchestrator config flag)
    settings_on = _make_bench_settings(use_source_snapshot=True)
    db_mgr_on = DatabaseConnectionManager(settings_on)
    report["part1_mid_extract_header_and_line_flag_on"] = _run_mid_extract_header_and_line_test(
        settings_on,
        db_mgr_on,
        logger,
        header_order_id=hdr_so_id,
        line_order_id=line_so_id,
        line_id=line_id,
        tax_bump=Decimal("15.0000"),
        qty_bump=Decimal("1.000"),
    )

    # ------------------------------------------------------------------
    # PART 2: 1x --full-reload: Timing, SCD2 History Preservation & Late-Update Correction
    # ------------------------------------------------------------------
    orch_on = EtlOrchestrator(settings_on, db_mgr_on, logger)

    # Pick a product that appears in FactSales and mutate its SCD2-tracked ProductName
    with db_mgr_on.connect("dw", allow_write=False, autocommit=True) as dw_ro:
        dc = dw_ro.cursor()
        dc.execute(
            """
            SELECT TOP 1 p.ProductCode, p.ProductKey, COUNT(*) AS fact_cnt
            FROM [dw].[DimProduct] p
            JOIN [dw].[FactSales] fs ON fs.ProductKey = p.ProductKey
            WHERE p.ProductKey > 0 AND p.IsCurrent = 1
            GROUP BY p.ProductCode, p.ProductKey
            ORDER BY p.ProductCode ASC;
            """
        )
        prod_code, v1_key, hist_fact_cnt = dc.fetchone()
        prod_code, v1_key, hist_fact_cnt = str(prod_code), int(v1_key), int(hist_fact_cnt)
        dc.close()

    # Mutate ProductName on BENCH_TEST -> creates SCD2 v2 on next incremental run
    w_prod = _open_bench_writer(settings_on, autocommit=False)
    try:
        pc = w_prod.cursor()
        pc.execute(
            "UPDATE core.Product SET ProductName = ProductName + ' (SCD2-V2)' WHERE ProductCode = ?;",
            prod_code,
        )
        pc.close()
        w_prod.commit()
    finally:
        w_prod.close()

    b_scd2 = orch_on.run_pipeline(trigger_source="Test")
    assert b_scd2.status == "Succeeded"

    # Inject a late update beyond 300s lookback on a non-reconciled column (OrderStatus)
    # Enable RCSI briefly on disposable BENCH_TEST to simulate non-blocking in-flight commit
    admin2 = _open_bench_writer(settings_on, autocommit=True)
    try:
        ac2 = admin2.cursor()
        ac2.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;")
        ac2.close()
    finally:
        admin2.close()

    w_late = _open_bench_writer(settings_on, autocommit=False)
    try:
        ts_late = datetime.now(timezone.utc).replace(tzinfo=None) - timedelta(seconds=600)
        lc = w_late.cursor()
        lc.execute(
            "UPDATE sales.SalesOrder SET OrderStatus = 'Picking', ModifiedAtUtc = ? WHERE SalesOrderID = ?;",
            ts_late, hdr_so_id,
        )
        lc.close()
        b_pre_full = orch_on.run_pipeline(trigger_source="Test")
        assert b_pre_full.status == "Succeeded"
        w_late.commit()
    finally:
        w_late.close()

    # Confirm silent drift before --full-reload
    with db_mgr_on.connect("dw", allow_write=False, autocommit=True) as dw_ro:
        dc = dw_ro.cursor()
        dc.execute("SELECT DISTINCT OrderStatus FROM [dw].[FactSales] WHERE SalesOrderID = ?;", hdr_so_id)
        dw_status_before_full = [str(r[0]) for r in dc.fetchall()]
        dc.close()

    # Time 1x --full-reload
    log_before_1x = _get_dw_log_usage(db_mgr_on)
    t0_1x = time.perf_counter()
    b_full_1x = orch_on.run_pipeline(trigger_source="Test", full_reload=True)
    full_1x_ms = round((time.perf_counter() - t0_1x) * 1000.0, 1)
    log_after_1x = _get_dw_log_usage(db_mgr_on)

    # Verify SCD2 preservation and late-update correction after 1x --full-reload
    with db_mgr_on.connect("dw", allow_write=False, autocommit=True) as dw_ro:
        dc = dw_ro.cursor()
        dc.execute(
            "SELECT ProductKey, IsCurrent, EffectiveFromUtc, EffectiveToUtc FROM [dw].[DimProduct] WHERE ProductCode = ? ORDER BY ProductKey;",
            prod_code,
        )
        scd2_versions = [
            {"product_key": int(r[0]), "is_current": bool(r[1]), "from": str(r[2]), "to": str(r[3])}
            for r in dc.fetchall()
        ]
        dc.execute(
            "SELECT COUNT(*) FROM [dw].[FactSales] WHERE ProductKey = ?;",
            v1_key,
        )
        hist_facts_on_v1_after = int(dc.fetchone()[0])
        dc.execute("SELECT DISTINCT OrderStatus FROM [dw].[FactSales] WHERE SalesOrderID = ?;", hdr_so_id)
        dw_status_after_full = [str(r[0]) for r in dc.fetchall()]
        dc.close()

    report["part2_full_reload_1x_scd2_and_late_update"] = {
        "status": b_full_1x.status,
        "total_ms": full_1x_ms,
        "rows_staged": b_full_1x.extraction.total_rows_staged if b_full_1x.extraction else 0,
        "extract_stage_ms": sum(t.duration_ms for t in b_full_1x.extraction.targets) if b_full_1x.extraction else 0,
        "dims_ms": sum(d.duration_ms for d in b_full_1x.dimensions.dimensions) if b_full_1x.dimensions else 0,
        "facts_ms": sum(f.duration_ms for f in b_full_1x.facts.facts) if b_full_1x.facts else 0,
        "dw_log_delta_mb": round(log_after_1x["used_log_mb"] - log_before_1x["used_log_mb"], 2),
        "scd2_product_code": prod_code,
        "scd2_versions_after_full_reload": scd2_versions,
        "scd2_two_versions_preserved": len(scd2_versions) == 2 and not scd2_versions[0]["is_current"] and scd2_versions[1]["is_current"],
        "historical_facts_on_v1_before": hist_fact_cnt,
        "historical_facts_on_v1_after": hist_facts_on_v1_after,
        "historical_v1_keys_preserved": hist_facts_on_v1_after == hist_fact_cnt,
        "late_update_order_id": hdr_so_id,
        "dw_status_before_full_reload": dw_status_before_full,
        "dw_status_after_full_reload": dw_status_after_full,
        "late_update_corrected": dw_status_after_full == ["Picking"],
    }

    # ------------------------------------------------------------------
    # PART 3: Soft Deletes vs Hard Deletes (Incremental & --full-reload)
    # ------------------------------------------------------------------
    del_results: dict[str, Any] = {}

    # 3A: Soft delete (IsDeleted = 1) on a fresh 1-line SalesOrder + SalesOrderLine
    w_sd = _open_bench_writer(settings_on, autocommit=False)
    try:
        sd_so_id, sd_sol_id = _insert_reconciled_sales_order(
            w_sd, tag="SOFTDEL", modified_at_utc=datetime.now(timezone.utc).replace(tzinfo=None)
        )
        w_sd.commit()
    finally:
        w_sd.close()
    assert orch_on.run_pipeline(trigger_source="Test").status == "Succeeded"

    w_sd2 = _open_bench_writer(settings_on, autocommit=False)
    try:
        now_sd = datetime.now(timezone.utc).replace(tzinfo=None)
        c = w_sd2.cursor()
        c.execute("UPDATE sales.SalesOrderLine SET IsDeleted = 1, ModifiedAtUtc = ? WHERE SalesOrderLineID = ?;", now_sd, sd_sol_id)
        c.execute(
            """
            UPDATE sales.SalesOrder
            SET IsDeleted = 1,
                SubTotalAmount = 0.0000,
                DiscountTotalAmount = 0.0000,
                TaxTotalAmount = 0.0000,
                OrderTotalAmount = 0.0000,
                ModifiedAtUtc = ?
            WHERE SalesOrderID = ?;
            """,
            now_sd, sd_so_id,
        )
        c.close()
        w_sd2.commit()
    finally:
        w_sd2.close()

    b_sd_inc = orch_on.run_pipeline(trigger_source="Test")
    with db_mgr_on.connect("dw", allow_write=False, autocommit=True) as dw_ro:
        dc = dw_ro.cursor()
        dc.execute("SELECT IsOrderDeleted, IsLineDeleted FROM [dw].[FactSales] WHERE SalesOrderLineID = ?;", sd_sol_id)
        r_sd_inc = dc.fetchone()
        sd_dw_inc_flag = bool(r_sd_inc[0]) and bool(r_sd_inc[1])
        dc.close()

    b_sd_full = orch_on.run_pipeline(trigger_source="Test", full_reload=True)
    with db_mgr_on.connect("dw", allow_write=False, autocommit=True) as dw_ro:
        dc = dw_ro.cursor()
        dc.execute("SELECT IsOrderDeleted, IsLineDeleted FROM [dw].[FactSales] WHERE SalesOrderLineID = ?;", sd_sol_id)
        r_sd_full = dc.fetchone()
        sd_dw_full_flag = bool(r_sd_full[0]) and bool(r_sd_full[1])
        dc.close()

    del_results["soft_delete_sales_order_line"] = {
        "sales_order_line_id": sd_sol_id,
        "incremental_status": b_sd_inc.status,
        "incremental_fact_sales_updated": next(f.rows_updated for f in b_sd_inc.facts.facts if f.fact_name == "FactSales"),
        "dw_is_deleted_after_incremental": sd_dw_inc_flag,
        "full_reload_status": b_sd_full.status,
        "dw_is_deleted_after_full_reload": sd_dw_full_flag,
    }

    # 3B: Hard delete (physical DELETE) on a fresh 1-line SalesOrder + SalesOrderLine
    w_hd = _open_bench_writer(settings_on, autocommit=False)
    try:
        hd_so_id, hd_sol_id = _insert_reconciled_sales_order(
            w_hd, tag="HARDDEL", modified_at_utc=datetime.now(timezone.utc).replace(tzinfo=None)
        )
        w_hd.commit()
    finally:
        w_hd.close()
    assert orch_on.run_pipeline(trigger_source="Test").status == "Succeeded"

    w_hd2 = _open_bench_writer(settings_on, autocommit=False)
    try:
        c = w_hd2.cursor()
        c.execute("DELETE FROM sales.SalesOrderLine WHERE SalesOrderLineID = ?;", hd_sol_id)
        c.execute("DELETE FROM sales.SalesOrder WHERE SalesOrderID = ?;", hd_so_id)
        c.close()
        w_hd2.commit()
    finally:
        w_hd2.close()

    hd_inc_outcome = "Succeeded"
    hd_inc_err = None
    try:
        orch_on.run_pipeline(trigger_source="Test")
    except DataQualityError as exc:
        hd_inc_outcome = "Failed_Reconciliation_Orphan_Detected"
        hd_inc_err = str(exc)

    hd_full_outcome = "Succeeded"
    hd_full_err = None
    try:
        orch_on.run_pipeline(trigger_source="Test", full_reload=True)
    except DataQualityError as exc:
        hd_full_outcome = "Failed_Reconciliation_Orphan_Persists_On_FullReload"
        hd_full_err = str(exc)

    with db_mgr_on.connect("dw", allow_write=False, autocommit=True) as dw_ro:
        dc = dw_ro.cursor()
        dc.execute("SELECT COUNT(*) FROM [dw].[FactSales] WHERE SalesOrderLineID = ?;", hd_sol_id)
        orphan_still_in_dw = int(dc.fetchone()[0])
        dc.close()

    del_results["hard_delete_sales_order_line"] = {
        "sales_order_line_id": hd_sol_id,
        "incremental_outcome": hd_inc_outcome,
        "incremental_error": hd_inc_err,
        "full_reload_outcome": hd_full_outcome,
        "full_reload_error": hd_full_err,
        "orphan_row_still_in_dw": orphan_still_in_dw == 1,
    }

    # 3C: Hard delete on a core dimension table (logistics.Carrier) -> CoreDisappearance DQ gate, never auto-deleted
    w_cd = _open_bench_writer(settings_on, autocommit=False)
    try:
        cc = w_cd.cursor()
        cc.execute(
            """
            SET NOCOUNT ON;
            DECLARE @ct NVARCHAR(30) = (SELECT TOP 1 CarrierType FROM logistics.Carrier ORDER BY CarrierID);
            INSERT INTO logistics.Carrier (CarrierCode, CarrierName, CarrierType, IsActive, CreatedAtUtc, ModifiedAtUtc)
            OUTPUT INSERTED.CarrierID
            VALUES ('HD-TEST', 'Hard Delete Test Carrier', @ct, 1, SYSUTCDATETIME(), SYSUTCDATETIME());
            """
        )
        hd_carrier_id = int(cc.fetchone()[0])
        cc.close()
        w_cd.commit()
    finally:
        w_cd.close()

    # Reset DW & Control cleanly so previous fact hard-delete doesn't mask carrier DQ check
    _reset_dw_and_control_test(db_mgr_on)
    assert orch_on.run_pipeline(trigger_source="Test").status == "Succeeded"

    # Now physically delete that Carrier from source (1 of 8 = 12.5% > 5% critical threshold)
    w_cd2 = _open_bench_writer(settings_on, autocommit=False)
    try:
        cc = w_cd2.cursor()
        cc.execute("DELETE FROM logistics.Carrier WHERE CarrierID = ?;", hd_carrier_id)
        cc.close()
        w_cd2.commit()
    finally:
        w_cd2.close()

    cd_inc_outcome = "Succeeded"
    cd_inc_err = None
    try:
        orch_on.run_pipeline(trigger_source="Test")
    except DataQualityError as exc:
        cd_inc_outcome = "Failed_DQ_CoreDisappearance_Critical"
        cd_inc_err = str(exc)

    with db_mgr_on.connect("dw", allow_write=False, autocommit=True) as dw_ro:
        dc = dw_ro.cursor()
        dc.execute("SELECT COUNT(*) FROM [dw].[DimCarrier] WHERE CarrierCode = 'HD-TEST';")
        carrier_preserved_in_dw = int(dc.fetchone()[0]) == 1
        dc.close()

    del_results["hard_delete_core_dimension_carrier"] = {
        "carrier_id": hd_carrier_id,
        "incremental_outcome": cd_inc_outcome,
        "incremental_error": cd_inc_err,
        "dim_row_preserved_not_deleted": carrier_preserved_in_dw,
    }

    report["part3_soft_vs_hard_deletes"] = del_results

    # ------------------------------------------------------------------
    # PART 4: 10x --full-reload Timing (on disposable BENCH_TEST)
    # ------------------------------------------------------------------
    scaled_counts = _scale_bench_source_to_10x(settings_on)
    _reset_dw_and_control_test(db_mgr_on)
    b_10x_init = orch_on.run_pipeline(trigger_source="Test")
    assert b_10x_init.status == "Succeeded"

    log_before_10x = _get_dw_log_usage(db_mgr_on)
    t0_10x = time.perf_counter()
    b_full_10x = orch_on.run_pipeline(trigger_source="Test", full_reload=True)
    full_10x_ms = round((time.perf_counter() - t0_10x) * 1000.0, 1)
    log_after_10x = _get_dw_log_usage(db_mgr_on)

    report["part4_full_reload_10x_timing"] = {
        "scaled_10x_source_counts": scaled_counts,
        "status": b_full_10x.status,
        "total_ms": full_10x_ms,
        "rows_staged": b_full_10x.extraction.total_rows_staged if b_full_10x.extraction else 0,
        "extract_stage_ms": sum(t.duration_ms for t in b_full_10x.extraction.targets) if b_full_10x.extraction else 0,
        "dims_ms": sum(d.duration_ms for d in b_full_10x.dimensions.dimensions) if b_full_10x.dimensions else 0,
        "facts_ms": sum(f.duration_ms for f in b_full_10x.facts.facts) if b_full_10x.facts else 0,
        "dims_inserted": b_full_10x.dimensions.total_inserted if b_full_10x.dimensions else 0,
        "facts_inserted": b_full_10x.facts.total_inserted if b_full_10x.facts else 0,
        "facts_updated": b_full_10x.facts.total_updated if b_full_10x.facts else 0,
        "dw_log_delta_mb": round(log_after_10x["used_log_mb"] - log_before_10x["used_log_mb"], 2),
    }

    # Clean TEST DW & Control DBs
    _reset_dw_and_control_test(db_mgr_on)

    out_path = REPO_ROOT / "08_Logs" / "phase11_snapshot_fullreload_validation.json"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(report, indent=2, default=str), encoding="utf-8")
    print(json.dumps(report, indent=2, default=str))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
