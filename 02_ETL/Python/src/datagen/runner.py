"""CLI runner for deterministic synthetic data generation (DEV-only, dry-run by default)."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from . import GENERATOR_VERSION
from .cleanup import cleanup_run
from .config import DatagenProfile, GENERATED_ROOT, RunManifest, load_profile, validate_run_id
from .db import fetch_table_counts, open_connection
from .masters import generate_masters, load_masters
from .procurement import load_procurement_and_post_receipts
from .sales_logistics import load_sales_and_logistics
from .validate import validate_run


def planned_counts(profile: DatagenProfile) -> dict[str, int]:
    return {
        "core.DistributionCentre": profile.distribution_centres,
        "core.Supplier": profile.suppliers,
        "core.ProductCategory": profile.product_categories,
        "core.Product": profile.products,
        "core.Customer": profile.customers,
        "logistics.Carrier": profile.carriers,
        "logistics.Vehicle": profile.vehicles,
        "procurement.PurchaseOrder": profile.purchase_orders,
        "procurement.PurchaseOrderLine_approx": profile.purchase_orders * profile.avg_po_lines,
        "sales.SalesOrder": profile.sales_orders,
        "sales.SalesOrderLine_approx": profile.sales_orders * ((profile.min_so_lines + profile.max_so_lines) // 2),
        "logistics.Delivery_approx": profile.sales_orders,
    }


def _check_existing_manifest(run_id: str, cfg_hash: str) -> None:
    target = GENERATED_ROOT / run_id / "manifest.json"
    if target.exists():
        existing = RunManifest.load(run_id, root=GENERATED_ROOT)
        if existing.status in {"COMPLETED", "RUNNING", "FAILED"}:
            raise RuntimeError(
                f"RUN-ID COLLISION: '{run_id}' already has status={existing.status}. "
                "Automatic cleanup is disabled. Inspect the manifest and run explicit "
                f"`--run-id {run_id} --cleanup --confirm` only after verifying ownership "
                "before reusing this run ID."
            )
        if existing.config_hash != cfg_hash and existing.status != "CLEANED_UP":
            raise RuntimeError(
                f"RUN-ID COLLISION: '{run_id}' already exists with different config_hash "
                f"({existing.config_hash[:12]} != {cfg_hash[:12]})."
            )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="FoodserviceDataPlatform Synthetic Data Generator")
    parser.add_argument("--profile", choices=["smoke", "small"], required=False, help="Generation profile.")
    parser.add_argument("--run-id", required=True, help="Run ID (2-16 uppercase alnum/underscore).")
    parser.add_argument("--seed", type=int, default=None, help="Optional seed override.")
    parser.add_argument("--database", default="DE_FOOD_SOURCE_DEV", help="Target database (DEV only).")
    parser.add_argument("--dry-run", action="store_true", help="Plan and validate in memory; no DB writes.")
    parser.add_argument("--confirm", action="store_true", help="Required explicit flag to execute DB writes.")
    parser.add_argument("--cleanup", action="store_true", help="Delete strictly SYN-<run_id>- owned rows.")
    args = parser.parse_args(argv)

    run_id = validate_run_id(args.run_id)

    if args.cleanup:
        if not args.confirm:
            raise SystemExit("SAFETY ABORT: --cleanup requires explicit --confirm.")
        with open_connection(database=args.database, allow_write=True) as conn:
            deleted = cleanup_run(conn, run_id)
        print(json.dumps({"action": "cleanup", "run_id": run_id, "deleted": deleted}, indent=2))
        return 0

    if not args.profile:
        raise SystemExit("ERROR: --profile is required unless --cleanup is set.")

    profile = load_profile(args.profile, seed_override=args.seed)
    cfg_hash = profile.config_hash()
    plan = planned_counts(profile)

    if args.dry_run or not args.confirm:
        ds = generate_masters(profile, run_id)
        existing_counts = {}
        actual_db = args.database
        try:
            with open_connection(database=args.database, allow_write=False) as conn:
                cur = conn.cursor()
                cur.execute("SELECT DB_NAME();")
                actual_db = str(cur.fetchone()[0])
                existing_counts = fetch_table_counts(cur)
        except Exception as exc:
            existing_counts = {"_read_note": str(exc)}

        summary = {
            "mode": "DRY_RUN",
            "generator_version": GENERATOR_VERSION,
            "run_id": run_id,
            "profile": profile.profile_name,
            "seed": profile.seed,
            "config_hash": cfg_hash,
            "target_database_verified": actual_db,
            "business_key_prefix": f"SYN-{run_id}-",
            "existing_row_counts": existing_counts,
            "planned_counts": plan,
            "in_memory_masters_generated": {
                "centres": len(ds.centres),
                "suppliers": len(ds.suppliers),
                "categories": len(ds.categories),
                "products": len(ds.products),
                "customers": len(ds.customers),
                "carriers": len(ds.carriers),
                "vehicles": len(ds.vehicles),
            },
            "execution_plan": [
                "1. Insert core + logistics master rows in FK order (commit per stage).",
                "2. Insert PO/Receipt docs and post stock via inventory.usp_PostPurchaseReceipt.",
                "3. Insert SO/Delivery docs, dispatch via usp_DispatchDelivery, confirm via usp_ConfirmDelivery.",
                "4. Validate all 4 reconciliation views and save manifest.json.",
            ],
            "note": "No database writes executed. Pass --confirm (without --dry-run) only after approval.",
        }
        print(json.dumps(summary, indent=2))
        return 0

    _check_existing_manifest(run_id, cfg_hash)
    manifest = RunManifest(
        run_id=run_id,
        profile=profile.profile_name,
        seed=profile.seed,
        config_hash=cfg_hash,
        target_database=args.database,
        business_key_prefix=f"SYN-{run_id}-",
        dry_run=False,
        planned_counts=plan,
    )
    manifest.save()

    try:
        with open_connection(database=args.database, allow_write=True) as conn:
            ds = generate_masters(profile, run_id)
            id_maps = load_masters(conn, ds)
            manifest.completed_stages.append("masters")
            manifest.actual_counts.update({k: len(v) for k, v in id_maps.items()})
            manifest.save()

            proc_counts = load_procurement_and_post_receipts(conn, profile, run_id, ds, id_maps)
            manifest.completed_stages.append("procurement")
            manifest.actual_counts.update(proc_counts)
            manifest.save()

            sl_counts = load_sales_and_logistics(conn, profile, run_id, ds, id_maps)
            manifest.completed_stages.append("sales_logistics")
            manifest.actual_counts.update(sl_counts)
            manifest.save()

            val = validate_run(conn, run_id)
            manifest.validation_results = val
            manifest.completed_stages.append("validation")
            manifest.mark_finished("COMPLETED" if val["passed"] else "FAILED")
            manifest.save()
    except Exception as exc:
        manifest.errors.append(str(exc))
        manifest.mark_finished("FAILED")
        manifest.save()
        raise

    print(manifest.model_dump_json(indent=2))
    return 0 if manifest.status == "COMPLETED" else 1


if __name__ == "__main__":
    raise SystemExit(main())
