"""Pydantic configuration profiles, SHA-256 hashing, and run manifest models."""

from __future__ import annotations

import hashlib
import json
import re
from datetime import date, datetime, timezone
from pathlib import Path
from typing import Any, Literal

from pydantic import BaseModel, Field, field_validator, model_validator

from . import GENERATOR_VERSION

_REPO_ROOT = Path(__file__).resolve().parents[4]
PROFILES_DIR = _REPO_ROOT / "02_ETL" / "Python" / "config" / "datagen"
GENERATED_ROOT = _REPO_ROOT / "03_Data" / "Generated"

_RUN_ID_RE = re.compile(r"^[A-Z0-9]{2,16}$")


class DatagenProfile(BaseModel):
    """Validated synthetic data generation profile."""

    profile_name: Literal["smoke", "small"]
    description: str = ""
    seed: int = Field(ge=0, le=2**32 - 1)
    start_date: date
    end_date: date
    distribution_centres: int = Field(ge=1, le=500)
    suppliers: int = Field(ge=1, le=50000)
    product_categories: int = Field(ge=1, le=5000)
    products: int = Field(ge=1, le=500000)
    customers: int = Field(ge=1, le=2000000)
    carriers: int = Field(ge=1, le=1000)
    vehicles: int = Field(ge=1, le=5000)
    purchase_orders: int = Field(ge=1, le=500000)
    avg_po_lines: int = Field(ge=1, le=20)
    sales_orders: int = Field(ge=1, le=2000000)
    min_so_lines: int = Field(ge=1, le=20)
    max_so_lines: int = Field(ge=1, le=20)
    partial_receipt_rate: float = Field(default=0.25, ge=0.0, le=1.0)
    partial_delivery_rate: float = Field(default=0.20, ge=0.0, le=1.0)
    failed_delivery_rate: float = Field(default=0.10, ge=0.0, le=1.0)
    returned_delivery_rate: float = Field(default=0.05, ge=0.0, le=1.0)
    cancelled_delivery_rate: float = Field(default=0.05, ge=0.0, le=1.0)
    alternate_supplier_rate: float = Field(default=0.20, ge=0.0, le=1.0)
    batch_size: int = Field(default=100, ge=1, le=1000)

    @model_validator(mode="after")
    def _check_ranges(self) -> "DatagenProfile":
        if self.end_date < self.start_date:
            raise ValueError("end_date must be >= start_date.")
        if self.max_so_lines < self.min_so_lines:
            raise ValueError("max_so_lines must be >= min_so_lines.")
        if (
            self.partial_delivery_rate
            + self.failed_delivery_rate
            + self.returned_delivery_rate
            + self.cancelled_delivery_rate
        ) > 0.90:
            raise ValueError("Combined exception delivery rates must not exceed 0.90.")
        if self.vehicles < self.carriers:
            raise ValueError("vehicles must be >= carriers so every carrier can have a vehicle.")
        return self

    def config_hash(self) -> str:
        """Return deterministic SHA-256 hash covering generator version and profile payload."""
        canonical = json.dumps(
            {"generator_version": GENERATOR_VERSION, "profile": self.model_dump(mode="json")},
            sort_keys=True,
            separators=(",", ":"),
        )
        return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def validate_run_id(run_id: str) -> str:
    """Validate run ID is strictly 2-16 uppercase alphanumeric characters.

    Underscores and SQL LIKE wildcards are explicitly rejected so run-scoped
    LIKE predicates can never match another run's records.
    """
    cleaned = run_id.strip().upper()
    if not _RUN_ID_RE.match(cleaned):
        raise ValueError(
            "run_id must be 2-16 uppercase alphanumeric characters only "
            "(A-Z, 0-9; no underscores, hyphens, or wildcards), e.g. 'SMK01'."
        )
    return cleaned


def load_profile(profile_name_or_path: str, seed_override: int | None = None) -> DatagenProfile:
    """Load a named profile JSON or explicit file path and validate with Pydantic."""
    candidate = Path(profile_name_or_path)
    if not candidate.exists():
        candidate = PROFILES_DIR / f"{profile_name_or_path}.json"
    if not candidate.exists():
        raise FileNotFoundError(f"Profile configuration not found: {profile_name_or_path}")
    data = json.loads(candidate.read_text(encoding="utf-8"))
    if seed_override is not None:
        data["seed"] = seed_override
    return DatagenProfile.model_validate(data)


class RunManifest(BaseModel):
    """Audit manifest persisted under 03_Data/Generated/<run_id>/manifest.json."""

    run_id: str
    generator_version: str = GENERATOR_VERSION
    profile: str
    seed: int
    config_hash: str
    target_database: str
    business_key_prefix: str
    dry_run: bool
    started_at_utc: str = Field(default_factory=lambda: datetime.now(timezone.utc).isoformat())
    ended_at_utc: str | None = None
    status: Literal["DRY_RUN", "RUNNING", "COMPLETED", "FAILED", "CLEANED_UP"] = "RUNNING"
    completed_stages: list[str] = Field(default_factory=list)
    planned_counts: dict[str, int] = Field(default_factory=dict)
    actual_counts: dict[str, int] = Field(default_factory=dict)
    validation_results: dict[str, Any] = Field(default_factory=dict)
    cleanup_eligible: bool = False
    errors: list[str] = Field(default_factory=list)

    @field_validator("run_id")
    @classmethod
    def _validate_id(cls, value: str) -> str:
        return validate_run_id(value)

    def path(self, root: Path = GENERATED_ROOT) -> Path:
        return root / self.run_id / "manifest.json"

    def save(self, root: Path = GENERATED_ROOT) -> Path:
        target = self.path(root)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(self.model_dump_json(indent=2) + "\n", encoding="utf-8")
        return target

    def mark_finished(self, status: Literal["DRY_RUN", "COMPLETED", "FAILED", "CLEANED_UP"]) -> None:
        self.status = status
        self.ended_at_utc = datetime.now(timezone.utc).isoformat()
        self.cleanup_eligible = status in {"COMPLETED", "FAILED"}

    @classmethod
    def load(cls, run_id: str, root: Path = GENERATED_ROOT) -> "RunManifest":
        valid_id = validate_run_id(run_id)
        target = root / valid_id / "manifest.json"
        if not target.exists():
            raise FileNotFoundError(f"Manifest not found for run_id={valid_id}: {target}")
        return cls.model_validate_json(target.read_text(encoding="utf-8"))
