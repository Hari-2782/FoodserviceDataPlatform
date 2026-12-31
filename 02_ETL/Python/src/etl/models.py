"""Typed domain and control-plane models for the Phase 8B ETL framework."""

from __future__ import annotations

from datetime import datetime
from decimal import Decimal
from typing import Literal
from uuid import UUID
from pydantic import BaseModel, Field

BatchStatus = Literal["Running", "Succeeded", "Failed", "Cancelled"]
TriggerSource = Literal["Manual", "Scheduled", "Retry", "Backfill", "Test"]
ExtractionStrategy = Literal["FULL_HASH", "COMPOSITE_TS_PK", "MONOTONIC_PK"]
DqSeverity = Literal["Info", "Warning", "Error", "Critical"]
QuarantineIssueType = Literal[
    "DqViolation", "CoreDisappearance", "OrphanFk", "DuplicateKey", "LateArriving"
]
QuarantineSeverity = Literal["Warning", "Error", "Critical"]
PayloadFormat = Literal["Json", "RawText", "ExternalUri"]


class PipelineRecord(BaseModel):
    pipeline_id: int
    pipeline_code: str
    pipeline_name: str
    target_layer: str
    source_database: str
    target_database: str
    is_enabled: bool


class BatchMetrics(BaseModel):
    rows_extracted: int = Field(default=0, ge=0)
    rows_staged: int = Field(default=0, ge=0)
    rows_inserted: int = Field(default=0, ge=0)
    rows_updated: int = Field(default=0, ge=0)
    rows_rejected: int = Field(default=0, ge=0)


class BatchRunRecord(BaseModel):
    batch_id: int
    pipeline_id: int
    run_guid: UUID
    retry_of_batch_id: int | None = None
    source_database: str
    target_database: str
    status: BatchStatus
    trigger_source: TriggerSource
    started_at_utc: datetime
    ended_at_utc: datetime | None = None
    staging_retained_until_utc: datetime | None = None
    rows_extracted: int = 0
    rows_staged: int = 0
    rows_inserted: int = 0
    rows_updated: int = 0
    rows_rejected: int = 0
    error_code: int | None = None
    error_message: str | None = None


class WatermarkState(BaseModel):
    watermark_id: int
    pipeline_id: int
    source_database: str
    source_schema: str
    source_table: str
    extraction_strategy: ExtractionStrategy
    primary_watermark_col: str | None = None
    secondary_key_col: str | None = None
    last_watermark_utc: datetime | None = None
    last_secondary_key: int | None = None
    lookback_seconds: int = Field(default=300, ge=0)
    last_reconciled_batch_id: int | None = None
    is_active: bool = True


class WatermarkUpdate(BaseModel):
    watermark_id: int = Field(gt=0)
    new_watermark_utc: datetime | None = None
    new_secondary_key: int | None = None


class DataQualityRecord(BaseModel):
    batch_id: int = Field(gt=0)
    rule_code: str = Field(min_length=1, max_length=40)
    rule_name: str = Field(min_length=1, max_length=150)
    target_object: str = Field(min_length=1, max_length=128)
    severity: DqSeverity
    passed: bool
    expected_value: str | None = None
    actual_value: str | None = None
    discrepancy_pct: Decimal | None = Field(default=None, ge=Decimal("0"))
    details: str | None = None


class QuarantineRecord(BaseModel):
    batch_id: int = Field(gt=0)
    source_table: str = Field(min_length=1, max_length=128)
    business_key: str = Field(min_length=1, max_length=200)
    issue_type: QuarantineIssueType
    severity: QuarantineSeverity
    reason: str = Field(min_length=1, max_length=500)
    payload_format: PayloadFormat = "Json"
    payload_json: str | None = None
    raw_payload: str | None = None
    payload_uri: str | None = None


class FinalisationOutcome(BaseModel):
    batch_id: int
    status: BatchStatus
    watermarks_advanced: int
    commit_verified_after_disconnect: bool = False
