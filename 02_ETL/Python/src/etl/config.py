"""Typed ETL configuration and strict environment/database allow-lists.

Deliberately separate from 02_ETL/Python/config/settings.py so datagen
write-safety controls remain completely untouched.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Literal
from dotenv import load_dotenv
from pydantic import BaseModel, Field, field_validator, model_validator

from .exceptions import ConfigurationError, SafetyAbortError

_REPO_ROOT = Path(__file__).resolve().parents[4]
_DEFAULT_PIPELINE_CONFIG = _REPO_ROOT / "02_ETL" / "Python" / "config" / "etl" / "pipeline.json"
_ENV_FILE = _REPO_ROOT / "02_ETL" / "Python" / "config" / ".env"

EtlEnvironment = Literal["test", "dev"]
AuthMode = Literal["windows", "sql"]
ConnectionRole = Literal["source", "dw", "control"]

# Hard allow-lists & permanently blocked targets
BLOCKED_ALWAYS_DATABASES: frozenset[str] = frozenset(
    {"DE_FOOD_SOURCE", "master", "model", "msdb", "tempdb"}
)
BLOCKED_ALWAYS_DATABASES_UPPER: frozenset[str] = frozenset(
    db.upper() for db in BLOCKED_ALWAYS_DATABASES
)
ALLOWED_SOURCE_DATABASES: frozenset[str] = frozenset({"DE_FOOD_SOURCE_DEV"})
ALLOWED_TEST_SOURCE_DATABASES: frozenset[str] = frozenset(
    {"DE_FOOD_SOURCE_DEV", "DE_FOOD_SOURCE_BENCH_TEST"}
)
ALLOWED_TEST_DW_DATABASES: frozenset[str] = frozenset({"DE_FOOD_DW_TEST"})
ALLOWED_TEST_CONTROL_DATABASES: frozenset[str] = frozenset({"DE_FOOD_CONTROL_TEST"})
ALLOWED_DEV_DW_DATABASES: frozenset[str] = frozenset({"DE_FOOD_DW"})
ALLOWED_DEV_CONTROL_DATABASES: frozenset[str] = frozenset({"DE_FOOD_CONTROL"})


class RetryPolicy(BaseModel):
    max_attempts: int = Field(default=3, ge=1, le=5)
    backoff_seconds: list[float] = Field(default_factory=lambda: [1.0, 3.0, 9.0])

    @model_validator(mode="after")
    def _validate_backoff(self) -> "RetryPolicy":
        if any(b < 0 for b in self.backoff_seconds):
            raise ValueError("backoff_seconds values must be non-negative.")
        if len(self.backoff_seconds) < max(0, self.max_attempts - 1):
            raise ValueError("backoff_seconds must provide at least max_attempts - 1 delays.")
        return self


class EnvironmentDatabases(BaseModel):
    source_database: str
    dw_database: str
    control_database: str

    @field_validator("source_database", "dw_database", "control_database")
    @classmethod
    def _non_blank(cls, value: str) -> str:
        cleaned = value.strip()
        if not cleaned:
            raise ValueError("Database name cannot be blank.")
        return cleaned


class EtlPipelineConfig(BaseModel):
    pipeline_code: str = Field(default="ETL_FOODSERVICE_DW", min_length=1, max_length=40)
    business_timezone: str = Field(default="Asia/Colombo")
    sql_server_timezone: str = Field(default="Sri Lanka Standard Time")
    chunk_size: int = Field(default=10000, ge=100, le=50000)
    default_lookback_seconds: int = Field(default=300, ge=0, le=86400)
    core_disappearance_critical_pct: float = Field(default=5.0, gt=0.0, le=100.0)
    staging_retention_days: int = Field(default=7, ge=1, le=365)
    use_source_snapshot_isolation: bool = Field(default=False)
    retry: RetryPolicy = Field(default_factory=RetryPolicy)
    environments: dict[EtlEnvironment, EnvironmentDatabases]


class SqlRoleCredentials(BaseModel):
    username: str = ""
    password: str = ""


class EtlSettings(BaseModel):
    """Runtime ETL settings combining pipeline.json, environment variables, and safety gates."""

    env: EtlEnvironment = "test"
    sql_server: str = Field(default_factory=lambda: os.getenv("SQL_SERVER", r"localhost\DEPROJECT_RE"))
    sql_driver: str = Field(default_factory=lambda: os.getenv("SQL_DRIVER", "ODBC Driver 18 for SQL Server"))
    encrypt: str = Field(default_factory=lambda: os.getenv("SQL_ENCRYPT", "yes"))
    trust_server_certificate: str = Field(
        default_factory=lambda: os.getenv("SQL_TRUST_SERVER_CERTIFICATE", "yes")
    )
    auth_mode: AuthMode = "windows"
    # Production (DE_FOOD_DW / DE_FOOD_CONTROL) writes are hard-blocked unless explicitly unlocked
    allow_production_writes: bool = False
    connection_timeout_seconds: int = Field(default=15, ge=5, le=120)
    command_timeout_seconds: int = Field(default=120, ge=10, le=1800)
    log_dir: Path = Field(default_factory=lambda: _REPO_ROOT / "08_Logs")
    pipeline: EtlPipelineConfig
    sql_credentials: dict[ConnectionRole, SqlRoleCredentials] = Field(default_factory=dict)

    @field_validator("sql_server", "sql_driver")
    @classmethod
    def _non_blank(cls, value: str) -> str:
        cleaned = value.strip()
        if not cleaned:
            raise ValueError("SQL Server setting cannot be blank.")
        return cleaned

    @model_validator(mode="after")
    def _validate_environment_and_auth(self) -> "EtlSettings":
        if self.env not in self.pipeline.environments:
            raise ConfigurationError(f"Environment '{self.env}' not defined in pipeline config.")
        dbs = self.databases
        for db in (dbs.source_database, dbs.dw_database, dbs.control_database):
            if db.strip().upper() in BLOCKED_ALWAYS_DATABASES_UPPER:
                raise SafetyAbortError(f"SAFETY ABORT: Database '{db}' is permanently blocked.")
        allowed_sources = (
            ALLOWED_TEST_SOURCE_DATABASES if self.env == "test" else ALLOWED_SOURCE_DATABASES
        )
        if dbs.source_database not in allowed_sources:
            raise SafetyAbortError(
                f"SAFETY ABORT: Source database '{dbs.source_database}' is not in "
                f"allowed source databases for env='{self.env}' ({sorted(allowed_sources)})."
            )
        if self.env == "test":
            if dbs.dw_database not in ALLOWED_TEST_DW_DATABASES:
                raise SafetyAbortError(
                    f"SAFETY ABORT: Test env DW database '{dbs.dw_database}' must be in "
                    f"{sorted(ALLOWED_TEST_DW_DATABASES)}."
                )
            if dbs.control_database not in ALLOWED_TEST_CONTROL_DATABASES:
                raise SafetyAbortError(
                    f"SAFETY ABORT: Test env Control database '{dbs.control_database}' must be in "
                    f"{sorted(ALLOWED_TEST_CONTROL_DATABASES)}."
                )
        else:
            if dbs.dw_database not in ALLOWED_DEV_DW_DATABASES:
                raise SafetyAbortError(
                    f"SAFETY ABORT: Dev/Prod DW database '{dbs.dw_database}' must be in "
                    f"{sorted(ALLOWED_DEV_DW_DATABASES)}."
                )
            if dbs.control_database not in ALLOWED_DEV_CONTROL_DATABASES:
                raise SafetyAbortError(
                    f"SAFETY ABORT: Dev/Prod Control database '{dbs.control_database}' must be in "
                    f"{sorted(ALLOWED_DEV_CONTROL_DATABASES)}."
                )
        if self.auth_mode == "sql":
            for role in ("source", "dw", "control"):
                creds = self.sql_credentials.get(role)
                if creds is None or not creds.username.strip() or not creds.password:
                    raise ConfigurationError(
                        f"SQL Authentication requires non-blank username and password for role '{role}'."
                    )
        return self

    @property
    def databases(self) -> EnvironmentDatabases:
        return self.pipeline.environments[self.env]

    def database_for_role(self, role: ConnectionRole) -> str:
        dbs = self.databases
        if role == "source":
            return dbs.source_database
        if role == "dw":
            return dbs.dw_database
        if role == "control":
            return dbs.control_database
        raise ConfigurationError(f"Unsupported connection role: {role}")

    def build_odbc_connection_string(self, role: ConnectionRole) -> str:
        target_db = self.database_for_role(role)
        base = (
            f"DRIVER={{{self.sql_driver}}};"
            f"SERVER={self.sql_server};"
            f"DATABASE={target_db};"
            f"Encrypt={self.encrypt};"
            f"TrustServerCertificate={self.trust_server_certificate};"
        )
        if self.auth_mode == "windows":
            return base + "Trusted_Connection=yes;"
        creds = self.sql_credentials[role]
        return base + f"UID={creds.username};PWD={creds.password};"


def load_etl_settings(
    *,
    env: EtlEnvironment = "test",
    config_path: Path | None = None,
    auth_mode: AuthMode = "windows",
    allow_production_writes: bool = False,
    sql_server: str | None = None,
    load_env_file: bool = True,
) -> EtlSettings:
    """Load and validate typed ETL settings from pipeline.json + environment variables."""
    if load_env_file and _ENV_FILE.exists():
        load_dotenv(_ENV_FILE)
    path = config_path or _DEFAULT_PIPELINE_CONFIG
    if not path.exists():
        raise ConfigurationError(f"ETL pipeline config file not found: {path}")
    raw = json.loads(path.read_text(encoding="utf-8"))
    pipeline_cfg = EtlPipelineConfig.model_validate(raw)

    kwargs: dict = {
        "env": env,
        "auth_mode": auth_mode,
        "allow_production_writes": allow_production_writes,
        "pipeline": pipeline_cfg,
    }
    if sql_server is not None:
        kwargs["sql_server"] = sql_server
    if auth_mode == "sql":
        kwargs["sql_credentials"] = {
            "source": SqlRoleCredentials(
                username=os.getenv("ETL_SOURCE_USER", ""),
                password=os.getenv("ETL_SOURCE_PASSWORD", ""),
            ),
            "dw": SqlRoleCredentials(
                username=os.getenv("ETL_DW_USER", ""),
                password=os.getenv("ETL_DW_PASSWORD", ""),
            ),
            "control": SqlRoleCredentials(
                username=os.getenv("ETL_CONTROL_USER", ""),
                password=os.getenv("ETL_CONTROL_PASSWORD", ""),
            ),
        }
    return EtlSettings(**kwargs)
