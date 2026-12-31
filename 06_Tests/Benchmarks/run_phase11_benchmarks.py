"""Phase 11 Performance, Scaling (1x & 10x), and Concurrent Source-Write Benchmark Suite.

Writes ONLY to disposable DE_FOOD_SOURCE_BENCH_TEST, DE_FOOD_DW_TEST, and DE_FOOD_CONTROL_TEST.
NEVER touches DE_FOOD_SOURCE, DE_FOOD_SOURCE_DEV, DE_FOOD_DW, or DE_FOOD_CONTROL.
"""

from __future__ import annotations

import ctypes
import json
import sys
import threading
import time
import tracemalloc
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

import pyodbc

REPO_ROOT = Path(__file__).resolve().parents[2]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.config import EtlPipelineConfig, EtlSettings, load_etl_settings
from src.etl.db import DatabaseConnectionManager, drain_cursor
from src.etl.exceptions import DataQualityError
from src.etl.extract.specs import ALL_STAGING_TARGETS
from src.etl.logging_config import configure_etl_logging
from src.etl.models import BatchMetrics
from src.etl.runner import EtlOrchestrator


class _PROCESS_MEMORY_COUNTERS(ctypes.Structure):
    _fields_ = [
        ("cb", ctypes.c_ulong),
        ("PageFaultCount", ctypes.c_ulong),
        ("PeakWorkingSetSize", ctypes.c_size_t),
        ("WorkingSetSize", ctypes.c_size_t),
        ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
        ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
        ("PagefileUsage", ctypes.c_size_t),
        ("PeakPagefileUsage", ctypes.c_size_t),
    ]


def _get_rss_mib() -> float:
    counters = _PROCESS_MEMORY_COUNTERS()
    counters.cb = ctypes.sizeof(counters)
    kernel32 = ctypes.windll.kernel32
    psapi = ctypes.windll.psapi
    kernel32.GetCurrentProcess.restype = ctypes.c_void_p
    psapi.GetProcessMemoryInfo.argtypes = [ctypes.c_void_p, ctypes.POINTER(_PROCESS_MEMORY_COUNTERS), ctypes.c_ulong]
    psapi.GetProcessMemoryInfo.restype = ctypes.c_int
    handle = kernel32.GetCurrentProcess()
    ok = psapi.GetProcessMemoryInfo(handle, ctypes.byref(counters), counters.cb)
    if not ok:
        return -1.0
    return round(counters.WorkingSetSize / (1024 * 1024), 2)


def _bench_settings() -> EtlSettings:
    base = load_etl_settings(env="test", auth_mode="windows")
    raw = base.pipeline.model_dump()
    raw["environments"]["test"]["source_database"] = "DE_FOOD_SOURCE_BENCH_TEST"
    settings = EtlSettings(env="test", auth_mode="windows", pipeline=EtlPipelineConfig.model_validate(raw))
    assert settings.databases.source_database == "DE_FOOD_SOURCE_BENCH_TEST"
    assert settings.databases.dw_database == "DE_FOOD_DW_TEST"
    assert settings.databases.control_database == "DE_FOOD_CONTROL_TEST"
    return settings


def _open_bench_writer(settings: EtlSettings, *, autocommit: bool = False) -> pyodbc.Connection:
    conn_str = settings.build_odbc_connection_string("source")
    conn = pyodbc.connect(conn_str, autocommit=autocommit, timeout=15)
    cur = conn.cursor()
    cur.execute("SELECT DB_NAME();")
    db_name = str(cur.fetchone()[0])
    cur.close()
    if db_name != "DE_FOOD_SOURCE_BENCH_TEST":
        conn.close()
        raise RuntimeError(f"SAFETY ABORT: Expected DE_FOOD_SOURCE_BENCH_TEST, got {db_name}")
    return conn


def _reset_dw_and_control_test(db_mgr: DatabaseConnectionManager) -> None:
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


def _get_dw_log_usage(db_mgr: DatabaseConnectionManager) -> dict[str, float]:
    with db_mgr.connect("dw", allow_write=False, autocommit=True) as conn:
        cur = conn.cursor()
        try:
            cur.execute(
                "SELECT total_log_size_in_bytes, used_log_space_in_bytes, used_log_space_in_percent FROM sys.dm_db_log_space_usage;"
            )
            tot, used, pct = cur.fetchone()
            return {
                "total_log_mb": round(float(tot) / (1024 * 1024), 2),
                "used_log_mb": round(float(used) / (1024 * 1024), 2),
                "used_log_pct": round(float(pct), 2),
            }
        finally:
            cur.close()


def _measure_pipeline_run(
    orch: EtlOrchestrator,
    db_mgr: DatabaseConnectionManager,
    *,
    label: str,
    measure_reader_block: bool = True,
) -> dict[str, Any]:
    log_before = _get_dw_log_usage(db_mgr)
    rss_before = _get_rss_mib()
    tracemalloc.start()

    reader_dim_wait: dict[str, Any] = {"wait_ms": None, "rows_seen": None, "error": None}
    reader_fact_wait: dict[str, Any] = {"wait_ms": None, "rows_seen": None, "error": None}
    reader_dim_thread: threading.Thread | None = None
    reader_fact_thread: threading.Thread | None = None
    pub_t0 = {"t": 0.0}
    pub_t1 = {"t": 0.0}

    def _reader_worker(sql: str, bucket: dict[str, Any]) -> None:
        rt0 = time.perf_counter()
        try:
            with db_mgr.connect("dw", allow_write=False, autocommit=True) as rconn:
                rcur = rconn.cursor()
                try:
                    rcur.execute("SET LOCK_TIMEOUT 60000;")
                    rcur.execute(sql)
                    bucket["rows_seen"] = int(rcur.fetchone()[0])
                finally:
                    rcur.close()
        except Exception as exc:
            bucket["error"] = str(exc)
        bucket["wait_ms"] = round((time.perf_counter() - rt0) * 1000.0, 1)

    def _on_after_dims(_bid: int, _dw_conn) -> None:
        nonlocal reader_dim_thread
        pub_t0["t"] = time.perf_counter()
        if measure_reader_block:
            reader_dim_thread = threading.Thread(
                target=_reader_worker,
                args=("SELECT COUNT(*) FROM [dw].[DimProduct];", reader_dim_wait),
                daemon=True,
            )
            reader_dim_thread.start()

    def _on_after_facts(_bid: int, _dw_conn) -> None:
        nonlocal reader_fact_thread
        if measure_reader_block:
            reader_fact_thread = threading.Thread(
                target=_reader_worker,
                args=("SELECT COUNT(*) FROM [dw].[FactSales];", reader_fact_wait),
                daemon=True,
            )
            reader_fact_thread.start()

    def _on_after_dw_commit(_bid: int) -> None:
        pub_t1["t"] = time.perf_counter()

    t_start = time.perf_counter()
    res = orch.run_pipeline(
        trigger_source="Test",
        after_dims_hook=_on_after_dims,
        after_facts_hook=_on_after_facts,
        after_dw_commit_hook=_on_after_dw_commit,
    )
    total_ms = round((time.perf_counter() - t_start) * 1000.0, 1)

    if reader_dim_thread is not None:
        reader_dim_thread.join(timeout=30)
    if reader_fact_thread is not None:
        reader_fact_thread.join(timeout=30)

    _, peak_py_bytes = tracemalloc.get_traced_memory()
    tracemalloc.stop()
    rss_after = _get_rss_mib()
    log_after = _get_dw_log_usage(db_mgr)

    ext_ms = sum(t.duration_ms for t in res.extraction.targets) if res.extraction else 0
    dim_ms = sum(d.duration_ms for d in res.dimensions.dimensions) if res.dimensions else 0
    fact_ms = sum(f.duration_ms for f in res.facts.facts) if res.facts else 0
    pub_ms = round((pub_t1["t"] - pub_t0["t"]) * 1000.0, 1) + dim_ms if pub_t1["t"] > pub_t0["t"] else (dim_ms + fact_ms)
    staged_rows = res.extraction.total_rows_staged if res.extraction else 0
    fact_rows = (res.facts.total_inserted + res.facts.total_updated) if res.facts else 0

    return {
        "label": label,
        "batch_id": res.batch_id,
        "status": res.status,
        "rows_staged": staged_rows,
        "dims_inserted": res.dimensions.total_inserted if res.dimensions else 0,
        "facts_inserted": res.facts.total_inserted if res.facts else 0,
        "facts_updated": res.facts.total_updated if res.facts else 0,
        "extract_stage_ms": ext_ms,
        "dims_ms": dim_ms,
        "facts_ms": fact_ms,
        "publication_txn_ms": round(pub_ms, 1),
        "total_ms": total_ms,
        "staged_rows_per_sec": round(staged_rows / (total_ms / 1000.0), 1) if total_ms > 0 else 0.0,
        "fact_rows_per_sec": round(fact_rows / (max(1, fact_ms) / 1000.0), 1),
        "python_tracemalloc_peak_mb": round(peak_py_bytes / (1024 * 1024), 2),
        "rss_before_mb": rss_before,
        "rss_after_mb": rss_after,
        "dw_log_before": log_before,
        "dw_log_after": log_after,
        "concurrent_reader_after_dims_dimproduct": reader_dim_wait,
        "concurrent_reader_after_facts_factsales": reader_fact_wait,
    }


def _scale_bench_source_to_10x(settings: EtlSettings) -> dict[str, int]:
    """Replicate 9x additional reconciled transactional waves inside DE_FOOD_SOURCE_BENCH_TEST."""
    conn = _open_bench_writer(settings, autocommit=False)
    cur = conn.cursor()
    try:
        # Capture baseline max IDs so we clone strictly the 1x base rows 9 times cleanly
        cur.execute(
            """
            SET NOCOUNT ON;
            DECLARE @MaxPO BIGINT = (SELECT MAX(PurchaseOrderID) FROM procurement.PurchaseOrder);
            DECLARE @MaxPR BIGINT = (SELECT MAX(PurchaseReceiptID) FROM procurement.PurchaseReceipt);
            DECLARE @MaxLot BIGINT = (SELECT MAX(InventoryLotID) FROM inventory.InventoryLot);
            DECLARE @MaxSO BIGINT = (SELECT MAX(SalesOrderID) FROM sales.SalesOrder);
            DECLARE @MaxDlv BIGINT = (SELECT MAX(DeliveryID) FROM logistics.Delivery);

            DECLARE @w INT = 1;
            WHILE @w <= 9
            BEGIN
                DECLARE @tag VARCHAR(16) = CONCAT('B10W', @w, '-');

                -- 1. PurchaseOrder + PurchaseOrderLine
                CREATE TABLE #POMap (OldID BIGINT PRIMARY KEY, NewID BIGINT);
                MERGE procurement.PurchaseOrder AS tgt
                USING (SELECT * FROM procurement.PurchaseOrder WHERE PurchaseOrderID <= @MaxPO) AS src
                ON 1 = 0
                WHEN NOT MATCHED THEN
                    INSERT (SourceSystemCode, SourcePurchaseOrderID, PurchaseOrderNumber, SupplierID, DistributionCentreID,
                            OrderDate, ExpectedDeliveryDate, OrderStatus, CurrencyCode, SubTotalAmount, DiscountTotalAmount,
                            TaxTotalAmount, OrderTotalAmount, IsDeleted, CreatedAtUtc, ModifiedAtUtc)
                    VALUES (src.SourceSystemCode, @tag + src.SourcePurchaseOrderID, @tag + src.PurchaseOrderNumber,
                            src.SupplierID, src.DistributionCentreID, src.OrderDate, src.ExpectedDeliveryDate,
                            src.OrderStatus, src.CurrencyCode, src.SubTotalAmount, src.DiscountTotalAmount,
                            src.TaxTotalAmount, src.OrderTotalAmount, src.IsDeleted, src.CreatedAtUtc, src.ModifiedAtUtc)
                OUTPUT src.PurchaseOrderID, INSERTED.PurchaseOrderID INTO #POMap(OldID, NewID);

                CREATE TABLE #POLMap (OldID BIGINT PRIMARY KEY, NewID BIGINT);
                MERGE procurement.PurchaseOrderLine AS tgt
                USING (
                    SELECT pol.*, m.NewID AS NewPOID
                    FROM procurement.PurchaseOrderLine pol
                    JOIN #POMap m ON m.OldID = pol.PurchaseOrderID
                ) AS src
                ON 1 = 0
                WHEN NOT MATCHED THEN
                    INSERT (PurchaseOrderID, LineNumber, SourceSystemCode, SourcePurchaseOrderLineID, ProductID,
                            OrderedQuantity, UnitCost, DiscountRate, DiscountAmount, IsDeleted, CreatedAtUtc, ModifiedAtUtc)
                    VALUES (src.NewPOID, src.LineNumber, src.SourceSystemCode, @tag + src.SourcePurchaseOrderLineID,
                            src.ProductID, src.OrderedQuantity, src.UnitCost, src.DiscountRate, src.DiscountAmount,
                            src.IsDeleted, src.CreatedAtUtc, src.ModifiedAtUtc)
                OUTPUT src.PurchaseOrderLineID, INSERTED.PurchaseOrderLineID INTO #POLMap(OldID, NewID);

                -- 2. PurchaseReceipt + PurchaseReceiptLine
                CREATE TABLE #PRMap (OldID BIGINT PRIMARY KEY, NewID BIGINT);
                MERGE procurement.PurchaseReceipt AS tgt
                USING (
                    SELECT pr.*, m.NewID AS NewPOID
                    FROM procurement.PurchaseReceipt pr
                    JOIN #POMap m ON m.OldID = pr.PurchaseOrderID
                    WHERE pr.PurchaseReceiptID <= @MaxPR
                ) AS src
                ON 1 = 0
                WHEN NOT MATCHED THEN
                    INSERT (SourceSystemCode, SourceReceiptID, ReceiptNumber, PurchaseOrderID, ReceiptDate,
                            SupplierDeliveryNote, ReceiptStatus, IsDeleted, CreatedAtUtc, ModifiedAtUtc)
                    VALUES (src.SourceSystemCode, @tag + src.SourceReceiptID, @tag + src.ReceiptNumber,
                            src.NewPOID, src.ReceiptDate, src.SupplierDeliveryNote, src.ReceiptStatus,
                            src.IsDeleted, src.CreatedAtUtc, src.ModifiedAtUtc)
                OUTPUT src.PurchaseReceiptID, INSERTED.PurchaseReceiptID INTO #PRMap(OldID, NewID);

                INSERT INTO procurement.PurchaseReceiptLine
                    (PurchaseReceiptID, PurchaseOrderID, PurchaseOrderLineID, LineNumber, SourceSystemCode,
                     SourceReceiptLineID, ReceivedQuantity, AcceptedQuantity, RejectedQuantity, RejectionReason,
                     LotNumber, ExpiryDate, IsDeleted, CreatedAtUtc, ModifiedAtUtc)
                SELECT
                    prm.NewID, pom.NewID, polm.NewID, prl.LineNumber, prl.SourceSystemCode,
                    @tag + prl.SourceReceiptLineID, prl.ReceivedQuantity, prl.AcceptedQuantity, prl.RejectedQuantity,
                    prl.RejectionReason, CASE WHEN prl.LotNumber IS NULL THEN NULL ELSE @tag + prl.LotNumber END,
                    prl.ExpiryDate, prl.IsDeleted, prl.CreatedAtUtc, prl.ModifiedAtUtc
                FROM procurement.PurchaseReceiptLine prl
                JOIN #PRMap prm ON prm.OldID = prl.PurchaseReceiptID
                JOIN #POMap pom ON pom.OldID = prl.PurchaseOrderID
                JOIN #POLMap polm ON polm.OldID = prl.PurchaseOrderLineID;

                -- 3. InventoryLot + InventoryBalance + InventoryTransaction
                CREATE TABLE #LotMap (OldID BIGINT PRIMARY KEY, NewID BIGINT);
                MERGE inventory.InventoryLot AS tgt
                USING (SELECT * FROM inventory.InventoryLot WHERE InventoryLotID <= @MaxLot) AS src
                ON 1 = 0
                WHEN NOT MATCHED THEN
                    INSERT (ProductID, DistributionCentreID, LotNumber, ExpiryDate, IsSystemGenerated, CreatedAtUtc)
                    VALUES (src.ProductID, src.DistributionCentreID, @tag + src.LotNumber, src.ExpiryDate,
                            src.IsSystemGenerated, src.CreatedAtUtc)
                OUTPUT src.InventoryLotID, INSERTED.InventoryLotID INTO #LotMap(OldID, NewID);

                INSERT INTO inventory.InventoryBalance
                    (InventoryLotID, OnHandQuantity, ReservedQuantity, LastMovementAtUtc, CreatedAtUtc, ModifiedAtUtc)
                SELECT lm.NewID, ib.OnHandQuantity, ib.ReservedQuantity, ib.LastMovementAtUtc, ib.CreatedAtUtc, ib.ModifiedAtUtc
                FROM inventory.InventoryBalance ib
                JOIN #LotMap lm ON lm.OldID = ib.InventoryLotID;

                INSERT INTO inventory.InventoryTransaction
                    (InventoryLotID, MovementType, QuantityChange, SourceDocumentType, SourceDocumentID,
                     SourceDocumentLineID, PostingReference, OccurredAtUtc, PostedAtUtc, CreatedBy, Notes)
                SELECT
                    lm.NewID, it.MovementType, it.QuantityChange, it.SourceDocumentType, it.SourceDocumentID,
                    it.SourceDocumentLineID, @tag + it.PostingReference, it.OccurredAtUtc, it.PostedAtUtc,
                    it.CreatedBy, it.Notes
                FROM inventory.InventoryTransaction it
                JOIN #LotMap lm ON lm.OldID = it.InventoryLotID;

                -- 4. SalesOrder + SalesOrderLine
                CREATE TABLE #SOMap (OldID BIGINT PRIMARY KEY, NewID BIGINT);
                MERGE sales.SalesOrder AS tgt
                USING (SELECT * FROM sales.SalesOrder WHERE SalesOrderID <= @MaxSO) AS src
                ON 1 = 0
                WHEN NOT MATCHED THEN
                    INSERT (SourceSystemCode, SourceOrderID, OrderNumber, CustomerID, DistributionCentreID,
                            OrderDate, RequiredDeliveryDate, OrderStatus, CurrencyCode, SubTotalAmount,
                            DiscountTotalAmount, TaxTotalAmount, OrderTotalAmount, IsDeleted, CreatedAtUtc, ModifiedAtUtc)
                    VALUES (src.SourceSystemCode, @tag + src.SourceOrderID, @tag + src.OrderNumber,
                            src.CustomerID, src.DistributionCentreID, src.OrderDate, src.RequiredDeliveryDate,
                            src.OrderStatus, src.CurrencyCode, src.SubTotalAmount, src.DiscountTotalAmount,
                            src.TaxTotalAmount, src.OrderTotalAmount, src.IsDeleted, src.CreatedAtUtc, src.ModifiedAtUtc)
                OUTPUT src.SalesOrderID, INSERTED.SalesOrderID INTO #SOMap(OldID, NewID);

                CREATE TABLE #SOLMap (OldID BIGINT PRIMARY KEY, NewID BIGINT);
                MERGE sales.SalesOrderLine AS tgt
                USING (
                    SELECT sol.*, m.NewID AS NewSOID
                    FROM sales.SalesOrderLine sol
                    JOIN #SOMap m ON m.OldID = sol.SalesOrderID
                ) AS src
                ON 1 = 0
                WHEN NOT MATCHED THEN
                    INSERT (SalesOrderID, LineNumber, SourceSystemCode, SourceOrderLineID, ProductID,
                            OrderedQuantity, UnitPrice, DiscountRate, DiscountAmount, IsDeleted, CreatedAtUtc, ModifiedAtUtc)
                    VALUES (src.NewSOID, src.LineNumber, src.SourceSystemCode, @tag + src.SourceOrderLineID,
                            src.ProductID, src.OrderedQuantity, src.UnitPrice, src.DiscountRate, src.DiscountAmount,
                            src.IsDeleted, src.CreatedAtUtc, src.ModifiedAtUtc)
                OUTPUT src.SalesOrderLineID, INSERTED.SalesOrderLineID INTO #SOLMap(OldID, NewID);

                -- 5. Delivery + DeliveryLine
                CREATE TABLE #DlvMap (OldID BIGINT PRIMARY KEY, NewID BIGINT);
                MERGE logistics.Delivery AS tgt
                USING (
                    SELECT d.*, m.NewID AS NewSOID
                    FROM logistics.Delivery d
                    JOIN #SOMap m ON m.OldID = d.SalesOrderID
                    WHERE d.DeliveryID <= @MaxDlv
                ) AS src
                ON 1 = 0
                WHEN NOT MATCHED THEN
                    INSERT (SourceSystemCode, SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID,
                            DistributionCentreID, CarrierID, VehicleID, RouteCode, StopSequence,
                            PlannedDeliveryDate, DispatchedAtUtc, DeliveredAtUtc, DeliveryStatus,
                            ProofOfDeliveryRef, ReceivedByName, FailureReason, IsDeleted, CreatedAtUtc, ModifiedAtUtc)
                    VALUES (src.SourceSystemCode, @tag + src.SourceDeliveryID, @tag + src.DeliveryNumber,
                            src.NewSOID, src.CustomerID, src.DistributionCentreID, src.CarrierID, src.VehicleID,
                            src.RouteCode, src.StopSequence, src.PlannedDeliveryDate, src.DispatchedAtUtc,
                            src.DeliveredAtUtc, src.DeliveryStatus, src.ProofOfDeliveryRef, src.ReceivedByName,
                            src.FailureReason, src.IsDeleted, src.CreatedAtUtc, src.ModifiedAtUtc)
                OUTPUT src.DeliveryID, INSERTED.DeliveryID INTO #DlvMap(OldID, NewID);

                INSERT INTO logistics.DeliveryLine
                    (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceSystemCode, SourceDeliveryLineID,
                     InventoryLotID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity,
                     LineExceptionReason, IsDeleted, CreatedAtUtc, ModifiedAtUtc)
                SELECT
                    dm.NewID, som.NewID, solm.NewID, dl.LineNumber, dl.SourceSystemCode, @tag + dl.SourceDeliveryLineID,
                    lm.NewID, dl.PlannedQuantity, dl.DispatchedQuantity, dl.DeliveredQuantity, dl.ReturnedQuantity,
                    dl.LineExceptionReason, dl.IsDeleted, dl.CreatedAtUtc, dl.ModifiedAtUtc
                FROM logistics.DeliveryLine dl
                JOIN #DlvMap dm ON dm.OldID = dl.DeliveryID
                JOIN #SOMap som ON som.OldID = dl.SalesOrderID
                JOIN #SOLMap solm ON solm.OldID = dl.SalesOrderLineID
                LEFT JOIN #LotMap lm ON lm.OldID = dl.InventoryLotID;

                DROP TABLE #DlvMap, #SOLMap, #SOMap, #LotMap, #PRMap, #POLMap, #POMap;
                SET @w += 1;
            END;
            """
        )
        drain_cursor(cur)
        conn.commit()

        cur.execute(
            """
            SELECT
                (SELECT COUNT(*) FROM sales.SalesOrderLine),
                (SELECT COUNT(*) FROM procurement.PurchaseOrderLine),
                (SELECT COUNT(*) FROM procurement.PurchaseReceiptLine),
                (SELECT COUNT(*) FROM inventory.InventoryTransaction),
                (SELECT COUNT(*) FROM logistics.DeliveryLine);
            """
        )
        r = cur.fetchone()
        return {
            "SalesOrderLine": int(r[0]),
            "PurchaseOrderLine": int(r[1]),
            "PurchaseReceiptLine": int(r[2]),
            "InventoryTransaction": int(r[3]),
            "DeliveryLine": int(r[4]),
        }
    finally:
        cur.close()
        conn.close()


def _insert_reconciled_sales_order(
    conn: pyodbc.Connection,
    *,
    tag: str,
    modified_at_utc: datetime,
) -> tuple[int, int]:
    """Insert a valid, reconciled 1-line SalesOrder + SalesOrderLine on DE_FOOD_SOURCE_BENCH_TEST."""
    cur = conn.cursor()
    try:
        cur.execute(
            """
            SET NOCOUNT ON;
            DECLARE @CustID BIGINT = (SELECT TOP 1 CustomerID FROM core.Customer ORDER BY CustomerID);
            DECLARE @DcID INT = (SELECT TOP 1 DistributionCentreID FROM core.DistributionCentre ORDER BY DistributionCentreID);
            DECLARE @ProdID INT = (SELECT TOP 1 ProductID FROM core.Product ORDER BY ProductID);
            INSERT INTO sales.SalesOrder
                (SourceSystemCode, SourceOrderID, OrderNumber, CustomerID, DistributionCentreID,
                 OrderDate, RequiredDeliveryDate, OrderStatus, CurrencyCode,
                 SubTotalAmount, DiscountTotalAmount, TaxTotalAmount, OrderTotalAmount,
                 IsDeleted, CreatedAtUtc, ModifiedAtUtc)
            OUTPUT INSERTED.SalesOrderID
            VALUES ('SYN_GEN', ?, ?, @CustID, @DcID, '2026-12-20', '2026-12-22', 'Confirmed', 'LKR',
                    100.0000, 0.0000, 15.0000, 115.0000, 0, ?, ?);
            """,
            f"CONC-SO-{tag}", f"CONC-SO-{tag}", modified_at_utc, modified_at_utc,
        )
        so_id = int(cur.fetchone()[0])
        cur.execute(
            """
            SET NOCOUNT ON;
            DECLARE @ProdID INT = (SELECT TOP 1 ProductID FROM core.Product ORDER BY ProductID);
            INSERT INTO sales.SalesOrderLine
                (SalesOrderID, LineNumber, SourceSystemCode, SourceOrderLineID, ProductID,
                 OrderedQuantity, UnitPrice, DiscountRate, DiscountAmount,
                 IsDeleted, CreatedAtUtc, ModifiedAtUtc)
            OUTPUT INSERTED.SalesOrderLineID
            VALUES (?, 1, 'SYN_GEN', ?, @ProdID, 2.000, 50.0000, 0.0000, 0.0000, 0, ?, ?);
            """,
            so_id, f"CONC-SOL-{tag}", modified_at_utc, modified_at_utc,
        )
        sol_id = int(cur.fetchone()[0])
        return so_id, sol_id
    finally:
        cur.close()


def _run_concurrent_experiments(
    settings: EtlSettings,
    db_mgr: DatabaseConnectionManager,
    orch: EtlOrchestrator,
) -> dict[str, Any]:
    results: dict[str, Any] = {}

    # Reset DW & Control and load clean 1x baseline first
    _reset_dw_and_control_test(db_mgr)
    base_res = orch.run_pipeline(trigger_source="Test")
    assert base_res.status == "Succeeded"

    # Exp A0: Header/line change BETWEEN extraction queries (after stg.SalesOrderLine, before remaining targets) under READ COMMITTED (RCSI=0)
    orig_extract_target = orch.staging.extract_and_stage_target
    injected_mid = {"done": False}

    def _wrapped_extract_target(*args, **kwargs):
        res_pair = orig_extract_target(*args, **kwargs)
        spec = kwargs.get("spec")
        if spec is not None and spec.staging_table == "[stg].[SalesOrderLine]" and not injected_mid["done"]:
            injected_mid["done"] = True
            w_mid = _open_bench_writer(settings, autocommit=False)
            try:
                _insert_reconciled_sales_order(
                    w_mid, tag="MID-EXT", modified_at_utc=datetime.now(timezone.utc).replace(tzinfo=None)
                )
                w_mid.commit()
            finally:
                w_mid.close()
        return res_pair

    exp_a0: dict[str, Any] = {}
    orch.staging.extract_and_stage_target = _wrapped_extract_target  # type: ignore[method-assign]
    try:
        try:
            orch.run_pipeline(trigger_source="Test")
            exp_a0["batch_result"] = "Succeeded"
        except DataQualityError as exc:
            exp_a0["batch_result"] = "Failed_Reconciliation"
            exp_a0["error"] = str(exc)
    finally:
        orch.staging.extract_and_stage_target = orig_extract_target  # type: ignore[method-assign]

    rec_a0 = orch.run_pipeline(trigger_source="Test")
    exp_a0["next_run_status"] = rec_a0.status
    exp_a0["next_run_facts_inserted"] = rec_a0.facts.total_inserted if rec_a0.facts else 0
    results["exp_a0_header_line_between_extraction_queries_rc"] = exp_a0

    # Exp A: Source write AFTER extraction and BEFORE reconciliation under default READ COMMITTED (RCSI=0)
    def inject_after_stage(_bid: int) -> None:
        w = _open_bench_writer(settings, autocommit=False)
        try:
            _insert_reconciled_sales_order(w, tag="RC-A", modified_at_utc=datetime.now(timezone.utc).replace(tzinfo=None))
            w.commit()
        finally:
            w.close()

    exp_a: dict[str, Any] = {}
    try:
        orch.run_pipeline(trigger_source="Test", after_stage_hook=inject_after_stage)
        exp_a["batch_result"] = "Succeeded"
    except DataQualityError as exc:
        exp_a["batch_result"] = "Failed_Reconciliation"
        exp_a["error"] = str(exc)
    rec_a = orch.run_pipeline(trigger_source="Test")
    exp_a["next_run_status"] = rec_a.status
    exp_a["next_run_facts_inserted"] = rec_a.facts.total_inserted if rec_a.facts else 0
    results["exp_a_write_before_recon_read_committed"] = exp_a

    # Exp B: In-flight transaction committing AFTER watermark read — INSIDE 300s lookback (-60s)
    w_in = _open_bench_writer(settings, autocommit=False)
    try:
        now_utc = datetime.now(timezone.utc).replace(tzinfo=None)
        _insert_reconciled_sales_order(w_in, tag="IN300", modified_at_utc=now_utc - timedelta(seconds=60))
        # Hold w_in UNCOMMITTED while Batch 1 runs? Under RCSI=0, a reader scanning SalesOrderLine blocks on uncommitted insert.
        # Enable RCSI + SNAPSHOT on disposable DE_FOOD_SOURCE_BENCH_TEST for true non-blocking in-flight simulation!
        w_in.rollback()
    finally:
        w_in.close()

    # Enable ALLOW_SNAPSHOT_ISOLATION + READ_COMMITTED_SNAPSHOT ONLY on disposable DE_FOOD_SOURCE_BENCH_TEST
    admin_conn = _open_bench_writer(settings, autocommit=True)
    try:
        acur = admin_conn.cursor()
        acur.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET ALLOW_SNAPSHOT_ISOLATION ON;")
        acur.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;")
        acur.close()
    finally:
        admin_conn.close()

    # Exp B (with RCSI ON so reader doesn't block on uncommitted writer): commit inside 300s lookback (-60s)
    w_in = _open_bench_writer(settings, autocommit=False)
    try:
        now_utc = datetime.now(timezone.utc).replace(tzinfo=None)
        _insert_reconciled_sales_order(w_in, tag="IN300", modified_at_utc=now_utc - timedelta(seconds=60))
        # Batch runs while w_in is still uncommitted -> sees pre-insert state, advances watermark to ~now_utc
        b_before = orch.run_pipeline(trigger_source="Test")
        assert b_before.status == "Succeeded"
        # Now commit w_in AFTER watermark read!
        w_in.commit()
    finally:
        w_in.close()

    # Next normal run (300s lookback): DOES it recover the -60s row?
    b_recover_in = orch.run_pipeline(trigger_source="Test")
    results["exp_b_inflight_commit_inside_300s_lookback"] = {
        "next_run_status": b_recover_in.status,
        "recovered_fact_sales_inserts": next(f.rows_inserted for f in b_recover_in.facts.facts if f.fact_name == "FactSales"),
        "recovered": b_recover_in.status == "Succeeded",
    }

    # Exp C: In-flight transaction committing AFTER watermark read — BEYOND 300s lookback (-600s)
    w_beyond = _open_bench_writer(settings, autocommit=False)
    try:
        now_utc = datetime.now(timezone.utc).replace(tzinfo=None)
        _insert_reconciled_sales_order(w_beyond, tag="BEYOND300", modified_at_utc=now_utc - timedelta(seconds=600))
        b_before2 = orch.run_pipeline(trigger_source="Test")
        assert b_before2.status == "Succeeded"
        w_beyond.commit()
    finally:
        w_beyond.close()

    exp_c: dict[str, Any] = {}
    try:
        orch.run_pipeline(trigger_source="Test")
        exp_c["normal_next_run"] = "Succeeded"
    except DataQualityError as exc:
        exp_c["normal_next_run"] = "Failed_Reconciliation_Detected_Missed_Row"
        exp_c["error"] = str(exc)
    # Full reload recovers the missed row cleanly!
    b_full_rec = orch.run_pipeline(trigger_source="Test", full_reload=True)
    exp_c["full_reload_recovery_status"] = b_full_rec.status
    exp_c["full_reload_fact_sales_inserted"] = next(f.rows_inserted for f in b_full_rec.facts.facts if f.fact_name == "FactSales")
    results["exp_c_inflight_commit_beyond_300s_lookback"] = exp_c

    # Exp D: Single SNAPSHOT transaction spanning extraction + reconciliation on DE_FOOD_SOURCE_BENCH_TEST
    # Insert a concurrent row AFTER extraction begins and BEFORE reconciliation -> SNAPSHOT sees consistent point-in-time!
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, snap_batch, snap_wms = orch.lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            with db_mgr.connect("source", allow_write=False, autocommit=True) as snap_src:
                scur = snap_src.cursor()
                scur.execute("SET TRANSACTION ISOLATION LEVEL SNAPSHOT;")
                scur.close()
                snap_src.autocommit = False
                # Start snapshot transaction by reading first table
                with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_stg:
                    wm_by_key = {(w.source_schema, w.source_table): w for w in snap_wms}
                    snap_updates = []
                    for spec in ALL_STAGING_TARGETS:
                        _, upds = orch.staging.extract_and_stage_target(
                            src_conn=snap_src, dw_conn=dw_stg, batch=snap_batch, spec=spec, wm_by_key=wm_by_key
                        )
                        snap_updates.extend(upds)

                # Concurrent OLTP write commits AFTER extraction and BEFORE reconciliation!
                w_conc = _open_bench_writer(settings, autocommit=False)
                try:
                    _insert_reconciled_sales_order(w_conc, tag="SNAP-CONC", modified_at_utc=datetime.now(timezone.utc).replace(tzinfo=None))
                    w_conc.commit()
                finally:
                    w_conc.close()

                # Reconcile inside the SAME SNAPSHOT transaction -> sees consistent snapshot (NO false failure!)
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

    # Next run picks up SNAP-CONC cleanly!
    next_after_snap = orch.run_pipeline(trigger_source="Test")
    results["exp_d_snapshot_isolation_concurrent_write"] = {
        "snapshot_batch_status": snap_fin.status,
        "snapshot_recon_passed": snap_recon.all_passed,
        "next_run_status": next_after_snap.status,
        "next_run_captured_concurrent_sales_line": next(f.rows_inserted for f in next_after_snap.facts.facts if f.fact_name == "FactSales"),
    }
    return results


def _clean_conc_rows_from_bench_source(settings: EtlSettings) -> None:
    admin = _open_bench_writer(settings, autocommit=True)
    try:
        acur = admin.cursor()
        acur.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET READ_COMMITTED_SNAPSHOT OFF WITH ROLLBACK IMMEDIATE;")
        acur.execute("ALTER DATABASE [DE_FOOD_SOURCE_BENCH_TEST] SET ALLOW_SNAPSHOT_ISOLATION OFF;")
        acur.close()
    finally:
        admin.close()

    conn = _open_bench_writer(settings, autocommit=False)
    cur = conn.cursor()
    try:
        cur.execute("DELETE FROM sales.SalesOrderLine WHERE SourceOrderLineID LIKE 'CONC-SOL-%';")
        cur.execute("DELETE FROM sales.SalesOrder WHERE SourceOrderID LIKE 'CONC-SO-%';")
        conn.commit()
    finally:
        cur.close()
        conn.close()


def main() -> int:
    settings = _bench_settings()
    db_mgr = DatabaseConnectionManager(settings)
    logger = configure_etl_logging(env="test", enable_file=False)
    orch = EtlOrchestrator(settings, db_mgr, logger)

    # Ensure clean 1x baseline on disposable DE_FOOD_SOURCE_BENCH_TEST
    _clean_conc_rows_from_bench_source(settings)

    report: dict[str, Any] = {"started_at_utc": datetime.now(timezone.utc).isoformat()}

    # 1. 1x Benchmarks
    _reset_dw_and_control_test(db_mgr)
    report["bench_1x_initial"] = _measure_pipeline_run(orch, db_mgr, label="1x_initial", measure_reader_block=True)
    report["bench_1x_incremental_noop"] = _measure_pipeline_run(orch, db_mgr, label="1x_incremental_noop", measure_reader_block=False)

    # 1x small-delta incremental (5 new SalesOrders + 5 SalesOrderLines)
    w_d1 = _open_bench_writer(settings, autocommit=False)
    try:
        now_d1 = datetime.now(timezone.utc).replace(tzinfo=None)
        for i in range(5):
            _insert_reconciled_sales_order(w_d1, tag=f"D1X-{i}", modified_at_utc=now_d1)
        w_d1.commit()
    finally:
        w_d1.close()
    report["bench_1x_incremental_delta5"] = _measure_pipeline_run(orch, db_mgr, label="1x_incremental_delta5", measure_reader_block=False)

    # 2. Concurrent Source-Write Experiments (at 1x before scaling to 10x)
    report["concurrency_experiments"] = _run_concurrent_experiments(settings, db_mgr, orch)

    # 3. Scale DE_FOOD_SOURCE_BENCH_TEST to 10x and run 10x Benchmarks
    report["scaled_10x_source_counts"] = _scale_bench_source_to_10x(settings)
    _reset_dw_and_control_test(db_mgr)
    report["bench_10x_initial"] = _measure_pipeline_run(orch, db_mgr, label="10x_initial", measure_reader_block=True)
    report["bench_10x_incremental_noop"] = _measure_pipeline_run(orch, db_mgr, label="10x_incremental_noop", measure_reader_block=False)

    # 10x small-delta incremental (5 new SalesOrders + 5 SalesOrderLines)
    w_d10 = _open_bench_writer(settings, autocommit=False)
    try:
        now_d10 = datetime.now(timezone.utc).replace(tzinfo=None)
        for i in range(5):
            _insert_reconciled_sales_order(w_d10, tag=f"D10X-{i}", modified_at_utc=now_d10)
        w_d10.commit()
    finally:
        w_d10.close()
    report["bench_10x_incremental_delta5"] = _measure_pipeline_run(orch, db_mgr, label="10x_incremental_delta5", measure_reader_block=False)

    # 4. Clean TEST DW & Control DBs
    _reset_dw_and_control_test(db_mgr)

    out_path = REPO_ROOT / "08_Logs" / "phase11_benchmark_results.json"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(report, indent=2, default=str), encoding="utf-8")
    print(json.dumps(report, indent=2, default=str))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
