"""Offline unit tests for the synthetic data generation framework (zero DB writes)."""

from __future__ import annotations

import sys
from decimal import Decimal
from pathlib import Path
from unittest.mock import MagicMock

import pytest
from pydantic import ValidationError

_PYTHON_ROOT = Path(__file__).resolve().parents[2] / "02_ETL" / "Python"
if str(_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(_PYTHON_ROOT))

from src.datagen import cleanup, runner  # noqa: E402
from src.datagen.config import (  # noqa: E402
    DatagenProfile,
    RunManifest,
    load_profile,
    validate_run_id,
)
from src.datagen.db import verify_target_database  # noqa: E402
from src.datagen.masters import generate_masters  # noqa: E402
from src.datagen.procurement import _assert_post_receipt_result  # noqa: E402
from src.datagen.rng import (  # noqa: E402
    derive_seed,
    escape_sql_like,
    make_code,
    q_money,
    q_qty,
    q_rate,
    q_unit_money,
    run_like_pattern,
)
from src.datagen.sales_logistics import _assert_confirm_result, _assert_dispatch_result  # noqa: E402


def test_profiles_load_and_validate() -> None:
    smoke = load_profile("smoke")
    small = load_profile("small")
    assert smoke.distribution_centres == 3
    assert smoke.sales_orders == 30
    assert small.distribution_centres == 10
    assert small.sales_orders == 500


def test_seed_reproducibility() -> None:
    p = load_profile("smoke")
    a = generate_masters(p, "SMK01")
    b = generate_masters(p, "SMK01")
    assert a == b


def test_independent_entity_streams() -> None:
    assert derive_seed(42, "Customer") != derive_seed(42, "Product")
    assert derive_seed(42, "Customer") == derive_seed(42, "Customer")
    assert derive_seed(42, "Customer") != derive_seed(43, "Customer")


def test_decimal_precision() -> None:
    assert q_qty("1.2345") == Decimal("1.235")
    assert q_money("10.5") == Decimal("10.5000")
    assert q_unit_money("99.999") == Decimal("100.00")
    assert q_rate("0.12345") == Decimal("0.1235")


def test_identifier_generation_and_bounds() -> None:
    assert make_code("SMK01", "SO", 7, width=5, max_len=30) == "SYN-SMK01-SO-00007"
    assert len(make_code("SMK01", "DC", 1, width=3, max_len=20)) <= 20
    with pytest.raises(ValueError, match="exceeds max_len"):
        make_code("VERY_LONG_RUN_ID", "PRD", 1, width=8, max_len=20)


def test_config_hash_stability_and_sensitivity() -> None:
    p1 = load_profile("smoke")
    p2 = load_profile("smoke")
    p3 = load_profile("smoke", seed_override=99999)
    assert p1.config_hash() == p2.config_hash()
    assert p1.config_hash() != p3.config_hash()


def test_invalid_configurations_rejected() -> None:
    base = load_profile("smoke").model_dump()
    with pytest.raises(ValidationError):
        DatagenProfile.model_validate({**base, "end_date": "2020-01-01"})
    with pytest.raises(ValidationError):
        DatagenProfile.model_validate({**base, "min_so_lines": 5, "max_so_lines": 2})
    with pytest.raises(ValidationError):
        DatagenProfile.model_validate({**base, "carriers": 5, "vehicles": 2})
    with pytest.raises(ValidationError):
        DatagenProfile.model_validate({**base, "partial_delivery_rate": 0.6, "failed_delivery_rate": 0.4})
    with pytest.raises(ValueError):
        validate_run_id("bad-id!")


def test_manifest_roundtrip_and_collision(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(runner, "GENERATED_ROOT", tmp_path)
    p = load_profile("smoke")
    m = RunManifest(
        run_id="SMK01",
        profile="smoke",
        seed=p.seed,
        config_hash=p.config_hash(),
        target_database="DE_FOOD_SOURCE_DEV",
        business_key_prefix="SYN-SMK01-",
        dry_run=False,
    )
    m.mark_finished("COMPLETED")
    m.save(root=tmp_path)
    loaded = RunManifest.load("SMK01", root=tmp_path)
    assert loaded.config_hash == p.config_hash()
    assert loaded.status == "COMPLETED"
    assert loaded.cleanup_eligible is True

    with pytest.raises(RuntimeError, match="RUN-ID COLLISION"):
        runner._check_existing_manifest("SMK01", p.config_hash())
    with pytest.raises(RuntimeError, match="RUN-ID COLLISION"):
        runner._check_existing_manifest("SMK01", "different-hash")


@pytest.mark.parametrize(
    "blocked_db",
    ["DE_FOOD_SOURCE", "DE_FOOD_DW", "DE_FOOD_CONTROL", "DE_FOOD_SOURCE_DEV_RESTORE_TEST"],
)
def test_write_safety_gate_blocks_protected_databases(blocked_db: str) -> None:
    cur = MagicMock()
    cur.fetchone.return_value = (blocked_db,)
    with pytest.raises(RuntimeError, match="SAFETY ABORT"):
        verify_target_database(cur, expected_db=blocked_db, allow_write=True)


@pytest.mark.parametrize(
    "bad_run_id",
    [
        "SMK_01",
        "_SMK01",
        "SMK01_",
        "SMK%01",
        "SMK[1]",
        "SMK-01",
        "SMK\\1",
        "SMK 01",
        "A",
        "A" * 17,
        "",
    ],
)
def test_invalid_and_wildcard_run_ids_rejected(bad_run_id: str) -> None:
    with pytest.raises(ValueError, match="uppercase alphanumeric"):
        validate_run_id(bad_run_id)


def test_cross_run_isolation_patterns() -> None:
    assert validate_run_id("smk01") == "SMK01"
    assert escape_sql_like("A_B%C[D\\E") == "A\\_B\\%C\\[D\\\\E"
    p1 = run_like_pattern("SMK1")
    p10 = run_like_pattern("SMK10")
    assert p1 == "SYN-SMK1-%"
    assert p10 == "SYN-SMK10-%"
    assert not "SYN-SMK10-PO-00001".startswith(p1[:-1])
    assert not "TEST-PO-INV-001".startswith(p1[:-1])
    assert run_like_pattern("SMK01", "LOT") == "SYN-SMK01-LOT-%"
    assert not "SYN-SMK01-PO-00001".startswith(run_like_pattern("SMK01", "LOT")[:-1])


def test_failed_and_running_run_ids_blocked_until_cleaned_up(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(runner, "GENERATED_ROOT", tmp_path)
    p = load_profile("smoke")

    m = RunManifest(
        run_id="FLR01",
        profile="smoke",
        seed=p.seed,
        config_hash=p.config_hash(),
        target_database="DE_FOOD_SOURCE_DEV",
        business_key_prefix="SYN-FLR01-",
        dry_run=False,
    )
    # RUNNING blocked
    m.save(root=tmp_path)
    with pytest.raises(RuntimeError, match="status=RUNNING"):
        runner._check_existing_manifest("FLR01", p.config_hash())

    # FAILED blocked (never auto-cleaned)
    m.mark_finished("FAILED")
    m.save(root=tmp_path)
    with pytest.raises(RuntimeError, match="status=FAILED"):
        runner._check_existing_manifest("FLR01", p.config_hash())

    # Allowed only after explicit CLEANED_UP state
    m.mark_finished("CLEANED_UP")
    m.save(root=tmp_path)
    runner._check_existing_manifest("FLR01", p.config_hash())


def test_cleanup_manifest_and_ownership_checks(tmp_path: Path) -> None:
    p = load_profile("smoke")
    base_kwargs = dict(
        run_id="CLN01",
        profile="smoke",
        seed=p.seed,
        config_hash=p.config_hash(),
        target_database="DE_FOOD_SOURCE_DEV",
        business_key_prefix="SYN-CLN01-",
        dry_run=False,
    )

    # Wrong target database
    bad_db = RunManifest(**{**base_kwargs, "target_database": "DE_FOOD_SOURCE"})
    bad_db.mark_finished("FAILED")
    with pytest.raises(RuntimeError, match="not DE_FOOD_SOURCE_DEV"):
        cleanup.verify_manifest_for_cleanup(bad_db, "CLN01")

    # DRY_RUN manifest rejected
    dry = RunManifest(**{**base_kwargs, "dry_run": True, "status": "DRY_RUN"})
    with pytest.raises(RuntimeError, match="DRY_RUN"):
        cleanup.verify_manifest_for_cleanup(dry, "CLN01")

    # RUNNING / CLEANED_UP rejected
    running = RunManifest(**base_kwargs)
    with pytest.raises(RuntimeError, match="not eligible"):
        cleanup.verify_manifest_for_cleanup(running, "CLN01")

    cleaned = RunManifest(**base_kwargs)
    cleaned.mark_finished("CLEANED_UP")
    with pytest.raises(RuntimeError, match="not eligible"):
        cleanup.verify_manifest_for_cleanup(cleaned, "CLN01")

    # Wrong prefix rejected
    bad_prefix = RunManifest(**{**base_kwargs, "business_key_prefix": "TEST-"})
    bad_prefix.mark_finished("FAILED")
    with pytest.raises(RuntimeError, match="business_key_prefix"):
        cleanup.verify_manifest_for_cleanup(bad_prefix, "CLN01")

    # DB ownership check refuses wrong database
    cur_bad_db = MagicMock()
    cur_bad_db.fetchone.return_value = ("DE_FOOD_SOURCE",)
    with pytest.raises(RuntimeError, match="SAFETY ABORT"):
        cleanup.verify_db_ownership(cur_bad_db, "CLN01")

    # DB ownership check aborts BEFORE any DELETE when foreign SourceSystemCode/actor matched
    valid_m = RunManifest(**base_kwargs)
    valid_m.mark_finished("FAILED")
    valid_m.save(root=tmp_path)
    cur_conflict = MagicMock()
    conn_conflict = MagicMock()
    conn_conflict.cursor.return_value = cur_conflict
    conflict_seq = [("DE_FOOD_SOURCE_DEV",), (1,)] + [(0,)] * 9
    cur_conflict.fetchone.side_effect = conflict_seq
    with pytest.raises(RuntimeError, match="OWNERSHIP ABORT"):
        cleanup.cleanup_run(conn_conflict, "CLN01", manifest_root=tmp_path)
    executed_sql = [call.args[0] for call in cur_conflict.execute.call_args_list]
    assert not any(sql.lstrip().upper().startswith("DELETE") for sql in executed_sql)
    assert not conn_conflict.commit.called

    # Every DELETE statement enforces ESCAPE '\' and strict ownership predicates where supported
    stmts = dict((lbl, sql) for lbl, sql, _params in cleanup._cleanup_delete_statements("CLN01"))
    assert len(stmts) == 20
    for lbl, sql in stmts.items():
        assert "ESCAPE '\\'" in sql, f"Missing ESCAPE clause on {lbl}"
    for lbl in (
        "procurement.PurchaseOrder",
        "procurement.PurchaseOrderLine",
        "procurement.PurchaseReceipt",
        "procurement.PurchaseReceiptLine",
        "sales.SalesOrder",
        "sales.SalesOrderLine",
        "logistics.Delivery",
        "logistics.DeliveryLine",
    ):
        assert "SourceSystemCode = ?" in stmts[lbl], f"Missing SourceSystemCode check on {lbl}"
    assert "it.CreatedBy = ?" in stmts["inventory.InventoryTransaction"]
    assert "de.RecordedBy = ?" in stmts["logistics.DeliveryEvent"]


def test_stored_procedure_result_assertions() -> None:
    # usp_PostPurchaseReceipt
    assert _assert_post_receipt_result((10, "Posted", 3), receipt_id=10, expected_min_rows=3) == 3
    for bad in [None, (99, "Posted", 3), (10, "AlreadyPosted", 0), (10, "Posted", 1)]:
        with pytest.raises(RuntimeError):
            _assert_post_receipt_result(bad, receipt_id=10, expected_min_rows=2)

    # usp_DispatchDelivery
    _assert_dispatch_result((20, "Dispatched", 4), delivery_id=20, expected_lines=4)
    for bad in [None, (99, "Dispatched", 4), (20, "AlreadyDispatched", 0), (20, "Dispatched", 2)]:
        with pytest.raises(RuntimeError):
            _assert_dispatch_result(bad, delivery_id=20, expected_lines=4)

    # usp_ConfirmDelivery
    _assert_confirm_result((30, "Confirmed", "Delivered", 4), delivery_id=30, expected_outcome="Delivered", expected_lines=4)
    for bad in [
        None,
        (99, "Confirmed", "Delivered", 4),
        (30, "AlreadyConfirmed", "Delivered", 0),
        (30, "Confirmed", "Failed", 4),
        (30, "Confirmed", "Delivered", 3),
    ]:
        with pytest.raises(RuntimeError):
            _assert_confirm_result(bad, delivery_id=30, expected_outcome="Delivered", expected_lines=4)
