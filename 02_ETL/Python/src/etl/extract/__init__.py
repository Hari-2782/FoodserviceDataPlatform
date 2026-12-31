"""Phase 8B.3 extraction primitives: canonical hashing, watermark predicates, and target specs."""

from .hashing import compute_row_hash, normalize_hash_value
from .specs import ALL_STAGING_TARGETS, StagingTargetSpec, get_target_specs
from .watermark_sql import (
    WatermarkPredicate,
    build_composite_predicate,
    build_monotonic_pk_predicate,
    merge_composite_watermark,
    merge_monotonic_watermark,
)

__all__ = [
    "ALL_STAGING_TARGETS",
    "StagingTargetSpec",
    "WatermarkPredicate",
    "build_composite_predicate",
    "build_monotonic_pk_predicate",
    "compute_row_hash",
    "get_target_specs",
    "merge_composite_watermark",
    "merge_monotonic_watermark",
    "normalize_hash_value",
]
