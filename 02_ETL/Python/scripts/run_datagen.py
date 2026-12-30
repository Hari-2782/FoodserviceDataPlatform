"""CLI entrypoint for FoodserviceDataPlatform synthetic data generator."""

from __future__ import annotations

import sys
from pathlib import Path

_PYTHON_ROOT = Path(__file__).resolve().parents[1]
if str(_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(_PYTHON_ROOT))

from src.datagen.runner import main

if __name__ == "__main__":
    raise SystemExit(main())
