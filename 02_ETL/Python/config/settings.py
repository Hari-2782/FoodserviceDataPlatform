"""Environment-backed database settings for FoodserviceDataPlatform.

Uses python-dotenv and pydantic without hardcoding credentials or secrets.
"""

from __future__ import annotations

import os
from pathlib import Path
from dotenv import load_dotenv
from pydantic import BaseModel, Field, field_validator


_CONFIG_DIR = Path(__file__).resolve().parent
_ENV_FILE = _CONFIG_DIR / ".env"
if _ENV_FILE.exists():
    load_dotenv(_ENV_FILE)


ALLOWED_DEV_WRITE_DATABASES: frozenset[str] = frozenset({"DE_FOOD_SOURCE_DEV"})
BLOCKED_WRITE_DATABASES: frozenset[str] = frozenset(
    {
        "DE_FOOD_SOURCE",
        "DE_FOOD_DW",
        "DE_FOOD_CONTROL",
        "DE_FOOD_SOURCE_DEV_RESTORE_TEST",
        "master",
        "model",
        "msdb",
        "tempdb",
    }
)


class DatabaseSettings(BaseModel):
    """Typed SQL Server connection settings loaded from environment variables."""

    sql_server: str = Field(default_factory=lambda: os.getenv("SQL_SERVER", r"localhost\DEPROJECT"))
    sql_database: str = Field(default_factory=lambda: os.getenv("SQL_DATABASE", "DE_FOOD_SOURCE_DEV"))
    sql_driver: str = Field(default_factory=lambda: os.getenv("SQL_DRIVER", "ODBC Driver 18 for SQL Server"))
    trust_server_certificate: str = Field(
        default_factory=lambda: os.getenv("SQL_TRUST_SERVER_CERTIFICATE", "yes")
    )
    encrypt: str = Field(default_factory=lambda: os.getenv("SQL_ENCRYPT", "yes"))

    @field_validator("sql_server", "sql_database", "sql_driver")
    @classmethod
    def _non_blank(cls, value: str) -> str:
        cleaned = value.strip()
        if not cleaned:
            raise ValueError("Database setting cannot be blank.")
        return cleaned

    def build_odbc_connection_string(self, database: str | None = None) -> str:
        target_db = (database or self.sql_database).strip()
        return (
            f"DRIVER={{{self.sql_driver}}};"
            f"SERVER={self.sql_server};"
            f"DATABASE={target_db};"
            "Trusted_Connection=yes;"
            f"Encrypt={self.encrypt};"
            f"TrustServerCertificate={self.trust_server_certificate};"
        )
