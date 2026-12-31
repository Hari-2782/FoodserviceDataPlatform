"""Offline unit tests for Phase 8B.4 dimension models, constants, and validation guards."""

from __future__ import annotations

import sys
from datetime import date
from pathlib import Path
from unittest.mock import MagicMock

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
ETL_PYTHON_ROOT = REPO_ROOT / "02_ETL" / "Python"
if str(ETL_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(ETL_PYTHON_ROOT))

from src.etl.config import load_etl_settings
from src.etl.db import DatabaseConnectionManager
from src.etl.dimensions.dim_date import NA_DATE_KEY, UNKNOWN_DATE_KEY, ensure_dim_date
from src.etl.dimensions.loader import (
    DimensionLoadMetrics,
    DimensionPipeline,
    SCD2_BASELINE_FROM_UTC,
    SCD2_OPEN_END_UTC,
    SENTINEL_NA_KEY,
    SENTINEL_UNKNOWN_KEY,
)
from src.etl.exceptions import FatalDbError
from src.etl.logging_config import configure_etl_logging


def test_dimension_sentinel_and_scd2_constants():
    assert UNKNOWN_DATE_KEY == 19000101
    assert NA_DATE_KEY == 99991231
    assert SENTINEL_UNKNOWN_KEY == -1
    assert SENTINEL_NA_KEY == -2
    assert SCD2_BASELINE_FROM_UTC < SCD2_OPEN_END_UTC


def test_ensure_dim_date_rejects_inverted_range():
    conn = MagicMock()
    with pytest.raises(ValueError, match="end_date must be >= start_date"):
        ensure_dim_date(conn, start_date=date(2030, 1, 1), end_date=date(2020, 1, 1))
    conn.cursor.assert_not_called()


def test_verify_sentinels_raises_when_missing():
    settings = load_etl_settings(env="test")
    db_mgr = DatabaseConnectionManager(settings, connector=MagicMock())
    logger = configure_etl_logging(env="test", enable_file=False)
    pipeline = DimensionPipeline(settings, db_mgr, logger)

    fake_cur = MagicMock()
    fake_cur.fetchone.return_value = (1,)  # missing one sentinel
    fake_cur.nextset.return_value = False
    fake_conn = MagicMock()
    fake_conn.cursor.return_value = fake_cur

    with pytest.raises(FatalDbError, match="Missing sentinel rows"):
        pipeline.verify_sentinels(fake_conn)
    fake_cur.close.assert_called_once()


def test_dimension_load_metrics_model():
    m = DimensionLoadMetrics(
        dimension_name="DimProduct",
        policy="SCD2",
        rows_inserted=532,
        rows_expired=1,
        rows_hydrated=1,
    )
    assert m.rows_inserted == 532
    assert m.rows_updated == 0
