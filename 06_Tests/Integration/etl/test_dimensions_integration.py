"""Live Phase 8B.4 integration tests against DE_FOOD_SOURCE_DEV (read-only) -> DE_FOOD_DW_TEST + DE_FOOD_CONTROL_TEST.

Preserves -1 and -2 sentinels and restores DE_FOOD_DW_TEST / DE_FOOD_CONTROL_TEST cleanly on teardown.
"""

from __future__ import annotations

import sys
from datetime import datetime, timedelta
from decimal import Decimal
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.batch import BatchLifecycleManager
from src.etl.config import load_etl_settings
from src.etl.control.repository import ControlRepository
from src.etl.db import DatabaseConnectionManager, drain_cursor
from src.etl.dimensions.loader import DimensionPipeline, SENTINEL_UNKNOWN_KEY
from src.etl.exceptions import DataQualityError
from src.etl.extract.hashing import compute_row_hash
from src.etl.extract.specs import ALL_STAGING_TARGETS
from src.etl.logging_config import configure_etl_logging
from src.etl.stage.loader import StagingPipeline

EXPECTED_DIM_COUNTS: dict[str, int] = {
    "DimDistributionCentre": 14,
    "DimSupplier": 61,
    "DimCarrier": 7,
    "DimProduct": 532,
    "DimCustomer": 520,
}


def _reset_dw_and_control_test(db_mgr: DatabaseConnectionManager) -> None:
    with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
        cur = dw_conn.cursor()
        try:
            # Remove non-sentinel dimension rows (preserve -1 and -2 sentinels!)
            for table, key_col in [
                ("[dw].[DimDistributionCentre]", "[DistributionCentreKey]"),
                ("[dw].[DimSupplier]", "[SupplierKey]"),
                ("[dw].[DimCarrier]", "[CarrierKey]"),
                ("[dw].[DimProduct]", "[ProductKey]"),
                ("[dw].[DimCustomer]", "[CustomerKey]"),
            ]:
                cur.execute(f"DELETE FROM {table} WHERE {key_col} > 0;")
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
                SET [LastWatermarkUtc] = NULL, [LastSecondaryKey] = NULL,
                    [LastReconciledBatchID] = NULL, [ModifiedAtUtc] = [CreatedAtUtc];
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


@pytest.fixture()
def dim_env():
    settings = load_etl_settings(env="test", auth_mode="windows")
    db_mgr = DatabaseConnectionManager(settings)
    repo = ControlRepository()
    logger = configure_etl_logging(env="test", enable_file=False)
    lifecycle = BatchLifecycleManager(settings, db_mgr, repo, logger)
    staging = StagingPipeline(settings, db_mgr, logger)
    dims = DimensionPipeline(settings, db_mgr, logger)

    _reset_dw_and_control_test(db_mgr)
    try:
        yield settings, db_mgr, repo, lifecycle, staging, dims
    finally:
        _reset_dw_and_control_test(db_mgr)


def test_full_dimension_load_reconciliation_and_idempotency(dim_env):
    _, db_mgr, _, lifecycle, staging, dims = dim_env

    # Batch 1: stage & load all dimensions
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch1, wms1 = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            staging.extract_and_stage_all(batch=batch1, watermarks=wms1)
            summary1 = dims.load_all_dimensions(batch=batch1)
        finally:
            lifecycle.release_lock(lock_conn)

    assert summary1.dim_date.sentinels_present == 2
    assert summary1.dim_date.total_rows >= 4020
    by_dim1 = {m.dimension_name: m for m in summary1.dimensions}
    for dim_name, expected in EXPECTED_DIM_COUNTS.items():
        assert by_dim1[dim_name].rows_inserted == expected
        assert by_dim1[dim_name].rows_updated == 0
        assert by_dim1[dim_name].rows_expired == 0

    # Batch 2: stage unchanged source & reload -> 100% idempotent (0 inserts/updates/expirations)
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch2, wms2 = lifecycle.open_batch(lock_conn, trigger_source="Test", abandon_stale=True)
        try:
            staging.extract_and_stage_all(batch=batch2, watermarks=wms2)
            summary2 = dims.load_all_dimensions(batch=batch2)
        finally:
            lifecycle.release_lock(lock_conn)

    by_dim2 = {m.dimension_name: m for m in summary2.dimensions}
    for dim_name in EXPECTED_DIM_COUNTS:
        assert by_dim2[dim_name].rows_inserted == 0
        assert by_dim2[dim_name].rows_updated == 0
        assert by_dim2[dim_name].rows_expired == 0


def test_scd2_dim_product_versioning_half_open_intervals_and_lookup(dim_env):
    _, db_mgr, _, lifecycle, staging, dims = dim_env

    # Batch 1 baseline
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch1, wms1 = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            staging.extract_and_stage_all(batch=batch1, watermarks=wms1)
            dims.load_all_dimensions(batch=batch1)
        finally:
            lifecycle.release_lock(lock_conn)

    # Pick one product and stage a modified version in Batch 2
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch2, _ = lifecycle.open_batch(lock_conn, trigger_source="Test", abandon_stale=True)
        try:
            with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
                cur = dw_conn.cursor()
                try:
                    cur.execute(
                        """
                        SELECT TOP 1 [ProductKey], [ProductCode], [ProductName], [CategoryCode], [CategoryName],
                               [ParentCategoryCode], [ParentCategoryName], [PrimarySupplierCode], [PrimarySupplierName],
                               [UnitOfMeasure], [UnitCost], [UnitPrice], [IsPerishable], [IsActive]
                        FROM [dw].[DimProduct]
                        WHERE [ProductKey] > 0 AND [IsCurrent] = 1
                        ORDER BY [ProductKey] ASC;
                        """
                    )
                    r = cur.fetchone()
                    v1_key = int(r[0])
                    code = str(r[1])
                    new_price = Decimal(r[11]) + Decimal("5.0000")
                    new_hash = compute_row_hash(list(r[1:11]) + [new_price, r[12], r[13]])

                    cur.execute(
                        """
                        INSERT INTO [stg].[Product]
                        (
                            [BatchID], [SourceDatabase], [SourceProductID], [ProductCode], [ProductName],
                            [CategoryCode], [CategoryName], [ParentCategoryCode], [ParentCategoryName],
                            [PrimarySupplierCode], [PrimarySupplierName], [UnitOfMeasure],
                            [UnitCost], [UnitPrice], [IsPerishable], [IsActive], [RowHash]
                        )
                        VALUES (?, 'DE_FOOD_SOURCE_DEV', 999, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                        """,
                        batch2.batch_id, code, r[2], r[3], r[4], r[5], r[6], r[7], r[8],
                        r[9], r[10], new_price, r[12], r[13], new_hash,
                    )
                    dw_conn.commit()
                finally:
                    cur.close()

                m2 = dims.load_dim_product_scd2(dw_conn, batch=batch2)
                assert m2.rows_expired == 1
                assert m2.rows_inserted == 1

                # Verify contiguous half-open intervals [1900-01-01, ChangeUtc) and [ChangeUtc, 9999-12-31)
                cur = dw_conn.cursor()
                try:
                    cur.execute(
                        """
                        SELECT [ProductKey], [EffectiveFromUtc], [EffectiveToUtc], [IsCurrent], [UnitPrice]
                        FROM [dw].[DimProduct]
                        WHERE [ProductCode] = ?
                        ORDER BY [EffectiveFromUtc] ASC;
                        """,
                        code,
                    )
                    versions = cur.fetchall()
                finally:
                    cur.close()

                assert len(versions) == 2
                v1, v2 = versions[0], versions[1]
                assert int(v1[0]) == v1_key and bool(v1[3]) is False
                assert int(v2[0]) != v1_key and bool(v2[3]) is True
                assert v1[2] == v2[1]  # Exact half-open boundary equality (zero gap, zero overlap)
                assert Decimal(v2[4]) == new_price

                # Historical effective-date lookups
                change_ts: datetime = v2[1]
                assert dims.lookup_scd2_product_key(
                    dw_conn, product_code=code, as_of_utc=change_ts - timedelta(seconds=1)
                ) == v1_key
                assert dims.lookup_scd2_product_key(
                    dw_conn, product_code=code, as_of_utc=change_ts
                ) == int(v2[0])
                assert dims.lookup_scd2_product_key(
                    dw_conn, product_code="NO-SUCH-PRODUCT", as_of_utc=change_ts
                ) == SENTINEL_UNKNOWN_KEY
        finally:
            lifecycle.release_lock(lock_conn)


def test_hybrid_scd1_scd2_dim_customer_and_inferred_hydration_and_dup_guard(dim_env):
    _, db_mgr, _, lifecycle, staging, dims = dim_env

    # Batch 1 baseline
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch1, wms1 = lifecycle.open_batch(lock_conn, trigger_source="Test")
        try:
            staging.extract_and_stage_all(batch=batch1, watermarks=wms1)
            dims.load_all_dimensions(batch=batch1)
        finally:
            lifecycle.release_lock(lock_conn)

    # Batch 2: SCD2 change on Customer (City -> 'Kandy') + Inferred Product stub hydration
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch2, _ = lifecycle.open_batch(lock_conn, trigger_source="Test", abandon_stale=True)
        try:
            with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
                # Create inferred stub first
                stub_key = dims.ensure_inferred_product(
                    dw_conn, product_code="PRD-LATE-001", batch_id=batch1.batch_id
                )
                assert stub_key > 0

                cur = dw_conn.cursor()
                try:
                    # Stage real product row for PRD-LATE-001
                    real_hash = compute_row_hash(["PRD-LATE-001", "Hydrated Product", "CAT1", "Cat", "N/A", "None", "SUP1", "Sup", "EA", Decimal("5"), Decimal("10"), False, True])
                    cur.execute(
                        """
                        INSERT INTO [stg].[Product]
                        (
                            [BatchID], [SourceDatabase], [SourceProductID], [ProductCode], [ProductName],
                            [CategoryCode], [CategoryName], [ParentCategoryCode], [ParentCategoryName],
                            [PrimarySupplierCode], [PrimarySupplierName], [UnitOfMeasure],
                            [UnitCost], [UnitPrice], [IsPerishable], [IsActive], [RowHash]
                        )
                        VALUES (?, 'DE_FOOD_SOURCE_DEV', 9999, 'PRD-LATE-001', 'Hydrated Product',
                                'CAT1', 'Cat', 'N/A', 'None', 'SUP1', 'Sup', 'EA', 5.0000, 10.0000, 0, 1, ?);
                        """,
                        batch2.batch_id, real_hash,
                    )

                    # Pick one customer and change SCD2 attribute City -> 'Kandy'
                    cur.execute(
                        """
                        SELECT TOP 1 [CustomerCode], [CustomerName], [Email], [Phone],
                               [CustomerType], [City], [Province], [HomeCentreCode], [HomeCentreName],
                               [IsActive], [RowHashScd1]
                        FROM [dw].[DimCustomer]
                        WHERE [CustomerKey] > 0 AND [IsCurrent] = 1
                        ORDER BY [CustomerKey] ASC;
                        """
                    )
                    c = cur.fetchone()
                    cust_code = str(c[0])
                    new_scd2_hash = compute_row_hash([c[4], "Kandy", c[6], c[7], c[8], c[9]])
                    cur.execute(
                        """
                        INSERT INTO [stg].[Customer]
                        (
                            [BatchID], [SourceDatabase], [SourceCustomerID], [CustomerCode],
                            [CustomerName], [Email], [Phone], [CustomerType], [City], [Province],
                            [HomeCentreCode], [HomeCentreName], [IsActive], [RowHashScd1], [RowHashScd2]
                        )
                        VALUES (?, 'DE_FOOD_SOURCE_DEV', 1, ?, ?, ?, ?, ?, 'Kandy', ?, ?, ?, ?, ?, ?);
                        """,
                        batch2.batch_id, cust_code, c[1], c[2], c[3], c[4], c[6], c[7], c[8], c[9], c[10], new_scd2_hash,
                    )
                    dw_conn.commit()
                finally:
                    cur.close()

                pm = dims.load_dim_product_scd2(dw_conn, batch=batch2)
                assert pm.rows_hydrated == 1 and pm.rows_inserted == 0 and pm.rows_expired == 0

                cm2 = dims.load_dim_customer_hybrid(dw_conn, batch=batch2)
                assert cm2.rows_expired == 1 and cm2.rows_inserted == 1

                # Verify hydrated product preserved exact stub surrogate key
                cur = dw_conn.cursor()
                try:
                    cur.execute("SELECT [ProductKey], [ProductName], [IsInferred] FROM [dw].[DimProduct] WHERE [ProductCode] = 'PRD-LATE-001';")
                    hp = cur.fetchone()
                    assert int(hp[0]) == stub_key and hp[1] == "Hydrated Product" and bool(hp[2]) is False
                finally:
                    cur.close()
        finally:
            lifecycle.release_lock(lock_conn)

    # Batch 3: SCD1 change on Customer (Email -> 'scd1@updated.lk') updates BOTH v1 and v2 in place!
    with db_mgr.connect("control", allow_write=True, autocommit=True) as lock_conn:
        _, batch3, _ = lifecycle.open_batch(lock_conn, trigger_source="Test", abandon_stale=True)
        try:
            with db_mgr.connect("dw", allow_write=True, autocommit=False) as dw_conn:
                cur = dw_conn.cursor()
                try:
                    cur.execute(
                        """
                        SELECT TOP 1 [CustomerName], [Phone], [CustomerType], [City], [Province],
                               [HomeCentreCode], [HomeCentreName], [IsActive], [RowHashScd2]
                        FROM [dw].[DimCustomer]
                        WHERE [CustomerCode] = ? AND [IsCurrent] = 1;
                        """,
                        cust_code,
                    )
                    c2 = cur.fetchone()
                    new_scd1_hash = compute_row_hash([c2[0], "scd1@updated.lk", c2[1]])
                    cur.execute(
                        """
                        INSERT INTO [stg].[Customer]
                        (
                            [BatchID], [SourceDatabase], [SourceCustomerID], [CustomerCode],
                            [CustomerName], [Email], [Phone], [CustomerType], [City], [Province],
                            [HomeCentreCode], [HomeCentreName], [IsActive], [RowHashScd1], [RowHashScd2]
                        )
                        VALUES (?, 'DE_FOOD_SOURCE_DEV', 1, ?, ?, 'scd1@updated.lk', ?, ?, ?, ?, ?, ?, ?, ?, ?);
                        """,
                        batch3.batch_id, cust_code, c2[0], c2[1], c2[2], c2[3], c2[4], c2[5], c2[6], c2[7], new_scd1_hash, c2[8],
                    )
                    # Also insert duplicate SupplierCode to verify duplicate guard raises DataQualityError
                    dup_hash = compute_row_hash(["SUP-DUP", "Dup", None, None, "LK", True])
                    for _ in range(2):
                        cur.execute(
                            """
                            INSERT INTO [stg].[Supplier]
                            ([BatchID], [SourceDatabase], [SourceSupplierID], [SupplierCode], [SupplierName], [Country], [IsActive], [RowHash])
                            VALUES (?, 'DE_FOOD_SOURCE_DEV', 1, 'SUP-DUP', 'Dup', 'LK', 1, ?);
                            """,
                            batch3.batch_id, dup_hash,
                        )
                    dw_conn.commit()
                finally:
                    cur.close()

                cm3 = dims.load_dim_customer_hybrid(dw_conn, batch=batch3)
                assert cm3.rows_updated == 2  # Both v1 (historical) and v2 (current) updated in place!
                assert cm3.rows_expired == 0 and cm3.rows_inserted == 0

                cur = dw_conn.cursor()
                try:
                    cur.execute("SELECT COUNT(*) FROM [dw].[DimCustomer] WHERE [CustomerCode] = ? AND [Email] = 'scd1@updated.lk';", cust_code)
                    assert int(cur.fetchone()[0]) == 2
                finally:
                    cur.close()

                with pytest.raises(DataQualityError, match="Duplicate business keys"):
                    dims.load_dim_supplier(dw_conn, batch=batch3)
        finally:
            lifecycle.release_lock(lock_conn)
