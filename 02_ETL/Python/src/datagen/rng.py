"""Deterministic RNG streams, Decimal helpers, and SYN-<run_id>- identifier builders."""

from __future__ import annotations

import hashlib
from decimal import Decimal, ROUND_HALF_UP
from faker import Faker
import numpy as np

QTY_QUANT = Decimal("0.001")
MONEY_QUANT = Decimal("0.0001")
UNIT_MONEY_QUANT = Decimal("0.01")
RATE_QUANT = Decimal("0.0001")


def derive_seed(base_seed: int, stream_name: str) -> int:
    """Derive an independent 32-bit seed per entity stream via SHA-256."""
    digest = hashlib.sha256(f"{base_seed}:{stream_name}".encode("utf-8")).digest()
    return int.from_bytes(digest[:4], byteorder="big", signed=False)


class EntityRngFactory:
    """Provides independent deterministic NumPy PCG64 + Faker instances per entity."""

    def __init__(self, base_seed: int) -> None:
        self.base_seed = base_seed

    def numpy_rng(self, stream_name: str) -> np.random.Generator:
        return np.random.default_rng(np.random.PCG64(derive_seed(self.base_seed, stream_name)))

    def faker(self, stream_name: str, locale: str = "en_US") -> Faker:
        fake = Faker(locale)
        fake.seed_instance(derive_seed(self.base_seed, stream_name))
        return fake


def q_qty(value: Decimal | int | float | str) -> Decimal:
    return Decimal(str(value)).quantize(QTY_QUANT, rounding=ROUND_HALF_UP)


def q_money(value: Decimal | int | float | str) -> Decimal:
    return Decimal(str(value)).quantize(MONEY_QUANT, rounding=ROUND_HALF_UP)


def q_unit_money(value: Decimal | int | float | str) -> Decimal:
    return Decimal(str(value)).quantize(UNIT_MONEY_QUANT, rounding=ROUND_HALF_UP)


def q_rate(value: Decimal | int | float | str) -> Decimal:
    return Decimal(str(value)).quantize(RATE_QUANT, rounding=ROUND_HALF_UP)


def make_code(run_id: str, entity_tag: str, seq: int, width: int = 5, max_len: int = 30) -> str:
    """Build deterministic run-scoped natural key fitting target VARCHAR constraint.

    Example: make_code('SMK01', 'SO', 1, width=5) -> 'SYN-SMK01-SO-00001' (18 chars <= 30)
    """
    code = f"SYN-{run_id}-{entity_tag}-{seq:0{width}d}"
    if len(code) > max_len:
        raise ValueError(f"Generated code '{code}' ({len(code)} chars) exceeds max_len={max_len}.")
    return code


def run_prefix(run_id: str) -> str:
    return f"SYN-{run_id}-"


def escape_sql_like(value: str, escape_char: str = "\\") -> str:
    """Escape SQL Server LIKE wildcard characters (\\, %, _, [)."""
    return (
        value.replace(escape_char, escape_char + escape_char)
        .replace("%", escape_char + "%")
        .replace("_", escape_char + "_")
        .replace("[", escape_char + "[")
    )


def run_like_pattern(run_id: str, entity_tag: str | None = None) -> str:
    """Return an escaped SQL LIKE prefix pattern matching strictly one run (and optional tag)."""
    base = f"SYN-{run_id}-{entity_tag}-" if entity_tag else f"SYN-{run_id}-"
    return f"{escape_sql_like(base)}%"
