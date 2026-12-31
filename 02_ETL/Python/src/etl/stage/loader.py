"""Chunked read-only source extraction and BatchID-scoped staging writes into stg.*."""

from __future__ import annotations

import time
from datetime import datetime
from typing import Any
import pyodbc
from pydantic import BaseModel, Field

from ..config import EtlSettings
from ..db import DatabaseConnectionManager, drain_cursor
from ..exceptions import ConfigurationError
from ..extract.hashing import compute_row_hash
from ..extract.specs import ALL_STAGING_TARGETS, StagingTargetSpec
from ..extract.watermark_sql import (
    WatermarkPredicate,
    build_composite_predicate,
    build_monotonic_pk_predicate,
    merge_composite_watermark,
    merge_monotonic_watermark,
)
from ..logging_config import CorrelatedLogger
from ..models import BatchRunRecord, WatermarkState, WatermarkUpdate
from ..retry import run_with_retry


class TargetExtractionMetrics(BaseModel):
    target_name: str
    staging_table: str
    strategy: str
    rows_extracted: int = Field(default=0, ge=0)
    rows_staged: int = Field(default=0, ge=0)
    chunks_written: int = Field(default=0, ge=0)
    duration_ms: int = Field(default=0, ge=0)


class ExtractionSummary(BaseModel):
    batch_id: int
    total_rows_extracted: int = 0
    total_rows_staged: int = 0
    targets: list[TargetExtractionMetrics] = Field(default_factory=list)
    watermark_updates: list[WatermarkUpdate] = Field(default_factory=list)


def _build_where_clause(
    spec: StagingTargetSpec,
    primary_wm: WatermarkState,
    header_wm: WatermarkState | None,
    *,
    full_reload: bool,
) -> WatermarkPredicate:
    if spec.strategy == "FULL_HASH":
        return WatermarkPredicate(sql="1 = 1", params=())

    if spec.strategy == "MONOTONIC_PK":
        assert spec.line_pk_expr is not None
        return build_monotonic_pk_predicate(
            primary_wm, pk_expr=spec.line_pk_expr, full_reload=full_reload
        )

    # COMPOSITE_TS_PK with header-to-line propagation
    assert spec.line_ts_expr is not None and spec.line_pk_expr is not None
    line_pred = build_composite_predicate(
        primary_wm,
        ts_expr=spec.line_ts_expr,
        pk_expr=spec.line_pk_expr,
        full_reload=full_reload,
    )
    if header_wm is None or spec.header_ts_expr is None or spec.header_pk_expr is None:
        return line_pred

    hdr_pred = build_composite_predicate(
        header_wm,
        ts_expr=spec.header_ts_expr,
        pk_expr=spec.header_pk_expr,
        full_reload=full_reload,
    )
    if hdr_pred.sql == "1 = 1" or line_pred.sql == "1 = 1":
        return WatermarkPredicate(sql="1 = 1", params=())

    return WatermarkPredicate(
        sql=f"({hdr_pred.sql} OR {line_pred.sql})",
        params=hdr_pred.params + line_pred.params,
    )


def _prepare_staging_row(
    spec: StagingTargetSpec,
    raw_row: Any,
    *,
    batch_id: int,
    source_database: str,
) -> tuple[Any, ...]:
    data_len = len(spec.staging_data_columns)
    data_vals = tuple(raw_row[:data_len])
    if spec.hash_mode == "single":
        row_hash = compute_row_hash(data_vals[i] for i in spec.hash_col_indices)
        return (batch_id, source_database) + data_vals + (row_hash,)
    if spec.hash_mode == "split_customer":
        h1 = compute_row_hash(data_vals[i] for i in spec.hash_col_indices)
        h2 = compute_row_hash(data_vals[i] for i in spec.hash_scd2_col_indices)
        return (batch_id, source_database) + data_vals + (h1, h2)
    return (batch_id, source_database) + data_vals


class StagingPipeline:
    """Extracts source deltas (read-only) and lands BatchID-scoped chunks into stg.*."""

    def __init__(
        self,
        settings: EtlSettings,
        db_manager: DatabaseConnectionManager,
        logger: CorrelatedLogger,
        *,
        specs: tuple[StagingTargetSpec, ...] = ALL_STAGING_TARGETS,
    ) -> None:
        self.settings = settings
        self.db_manager = db_manager
        self.logger = logger
        self.specs = specs

    def _index_watermarks(
        self, watermarks: list[WatermarkState]
    ) -> dict[tuple[str, str], WatermarkState]:
        return {(w.source_schema, w.source_table): w for w in watermarks}

    def _write_chunk(
        self,
        dw_conn: pyodbc.Connection,
        insert_sql: str,
        rows: list[tuple[Any, ...]],
    ) -> None:
        cur = dw_conn.cursor()
        try:
            cur.fast_executemany = True
            cur.executemany(insert_sql, rows)
            drain_cursor(cur)
            dw_conn.commit()
        except Exception:
            try:
                dw_conn.rollback()
            except Exception:
                pass
            raise
        finally:
            try:
                cur.close()
            except Exception:
                pass

    def extract_and_stage_target(
        self,
        *,
        src_conn: pyodbc.Connection,
        dw_conn: pyodbc.Connection,
        batch: BatchRunRecord,
        spec: StagingTargetSpec,
        wm_by_key: dict[tuple[str, str], WatermarkState],
        full_reload: bool = False,
        dry_run: bool = False,
    ) -> tuple[TargetExtractionMetrics, list[WatermarkUpdate]]:
        if spec.primary_watermark_key not in wm_by_key:
            raise ConfigurationError(
                f"Active watermark missing for {spec.primary_watermark_key[0]}.{spec.primary_watermark_key[1]}."
            )
        primary_wm = wm_by_key[spec.primary_watermark_key]
        header_wm: WatermarkState | None = None
        if spec.header_watermark_key is not None:
            if spec.header_watermark_key not in wm_by_key:
                raise ConfigurationError(
                    f"Active header watermark missing for {spec.header_watermark_key[0]}.{spec.header_watermark_key[1]}."
                )
            header_wm = wm_by_key[spec.header_watermark_key]

        predicate = _build_where_clause(spec, primary_wm, header_wm, full_reload=full_reload)
        select_sql = spec.select_sql_template.format(WHERE_CLAUSE=predicate.sql)
        insert_sql = spec.build_insert_sql()
        chunk_size = self.settings.pipeline.chunk_size
        source_db = self.settings.databases.source_database
        data_len = len(spec.staging_data_columns)

        t0 = time.perf_counter()
        rows_extracted = 0
        rows_staged = 0
        chunks_written = 0

        # Track high-water marks observed during extraction
        obs_hdr_ts: datetime | None = None
        obs_hdr_pk: int | None = None
        obs_line_ts: datetime | None = None
        obs_line_pk: int | None = None

        src_cur = src_conn.cursor()
        try:
            src_cur.execute(select_sql, *predicate.params)
            while True:
                raw_chunk = src_cur.fetchmany(chunk_size)
                if not raw_chunk:
                    break
                rows_extracted += len(raw_chunk)

                staged_chunk: list[tuple[Any, ...]] = []
                for raw_row in raw_chunk:
                    if spec.strategy == "COMPOSITE_TS_PK" and spec.trailing_wm_cols == 4:
                        h_ts = raw_row[data_len]
                        h_pk = int(raw_row[data_len + 1])
                        l_ts = raw_row[data_len + 2]
                        l_pk = int(raw_row[data_len + 3])
                        obs_hdr_ts, obs_hdr_pk = merge_composite_watermark(
                            obs_hdr_ts, obs_hdr_pk, h_ts, h_pk
                        )
                        obs_line_ts, obs_line_pk = merge_composite_watermark(
                            obs_line_ts, obs_line_pk, l_ts, l_pk
                        )
                    elif spec.strategy == "MONOTONIC_PK" and spec.trailing_wm_cols == 1:
                        l_pk = int(raw_row[data_len])
                        obs_line_pk = merge_monotonic_watermark(obs_line_pk, l_pk)

                    if not dry_run:
                        staged_chunk.append(
                            _prepare_staging_row(
                                spec, raw_row, batch_id=batch.batch_id, source_database=source_db
                            )
                        )

                if not dry_run and staged_chunk:
                    run_with_retry(
                        lambda rows=staged_chunk: self._write_chunk(dw_conn, insert_sql, rows),
                        self.settings.pipeline.retry,
                        operation_name=f"STAGE_{spec.name}",
                        logger=self.logger,
                    )
                    rows_staged += len(staged_chunk)
                    chunks_written += 1

            drain_cursor(src_cur)
        finally:
            try:
                src_cur.close()
            except Exception:
                pass

        duration_ms = int((time.perf_counter() - t0) * 1000)

        # Build monotonic WatermarkUpdate records for this target's 1 or 2 watermarks
        wm_updates: list[WatermarkUpdate] = []
        if spec.strategy == "FULL_HASH":
            next_ts = batch.started_at_utc
            if primary_wm.last_watermark_utc is not None and primary_wm.last_watermark_utc > next_ts:
                next_ts = primary_wm.last_watermark_utc
            wm_updates.append(
                WatermarkUpdate(
                    watermark_id=primary_wm.watermark_id,
                    new_watermark_utc=next_ts,
                    new_secondary_key=None,
                )
            )
        elif spec.strategy == "MONOTONIC_PK":
            merged_pk = merge_monotonic_watermark(primary_wm.last_secondary_key, obs_line_pk)
            if merged_pk is not None:
                wm_updates.append(
                    WatermarkUpdate(
                        watermark_id=primary_wm.watermark_id,
                        new_watermark_utc=None,
                        new_secondary_key=merged_pk,
                    )
                )
        elif spec.strategy == "COMPOSITE_TS_PK":
            if header_wm is not None:
                h_ts, h_pk = merge_composite_watermark(
                    header_wm.last_watermark_utc, header_wm.last_secondary_key, obs_hdr_ts, obs_hdr_pk
                )
                if h_ts is not None and h_pk is not None:
                    wm_updates.append(
                        WatermarkUpdate(
                            watermark_id=header_wm.watermark_id,
                            new_watermark_utc=h_ts,
                            new_secondary_key=h_pk,
                        )
                    )
            l_ts, l_pk = merge_composite_watermark(
                primary_wm.last_watermark_utc, primary_wm.last_secondary_key, obs_line_ts, obs_line_pk
            )
            if l_ts is not None and l_pk is not None:
                wm_updates.append(
                    WatermarkUpdate(
                        watermark_id=primary_wm.watermark_id,
                        new_watermark_utc=l_ts,
                        new_secondary_key=l_pk,
                    )
                )

        metrics = TargetExtractionMetrics(
            target_name=spec.name,
            staging_table=spec.staging_table,
            strategy=spec.strategy,
            rows_extracted=rows_extracted,
            rows_staged=rows_staged,
            chunks_written=chunks_written,
            duration_ms=duration_ms,
        )
        self.logger.info(
            "Completed target extraction and staging.",
            step="STAGE",
            target=spec.name,
            staging_table=spec.staging_table,
            strategy=spec.strategy,
            rows_extracted=rows_extracted,
            rows_staged=rows_staged,
            chunks_written=chunks_written,
            duration_ms=duration_ms,
            dry_run=dry_run,
        )
        return metrics, wm_updates

    def extract_and_stage_all(
        self,
        *,
        batch: BatchRunRecord,
        watermarks: list[WatermarkState],
        full_reload: bool = False,
        dry_run: bool = False,
        src_conn: pyodbc.Connection | None = None,
    ) -> ExtractionSummary:
        """Run extraction & BatchID-scoped staging across all 10 targets (all 14 watermarks).

        When ``src_conn`` is provided by the caller (e.g., an active SNAPSHOT transaction),
        all extraction queries share that connection without closing or committing it.
        """
        wm_by_key = self._index_watermarks(watermarks)
        summary = ExtractionSummary(batch_id=batch.batch_id)

        def _run_with_source(active_src_conn: pyodbc.Connection) -> None:
            with self.db_manager.connect("dw", allow_write=not dry_run, autocommit=False) as dw_conn:
                for spec in self.specs:
                    metrics, updates = self.extract_and_stage_target(
                        src_conn=active_src_conn,
                        dw_conn=dw_conn,
                        batch=batch,
                        spec=spec,
                        wm_by_key=wm_by_key,
                        full_reload=full_reload,
                        dry_run=dry_run,
                    )
                    summary.targets.append(metrics)
                    summary.total_rows_extracted += metrics.rows_extracted
                    summary.total_rows_staged += metrics.rows_staged
                    summary.watermark_updates.extend(updates)

        if src_conn is not None:
            _run_with_source(src_conn)
        else:
            with self.db_manager.connect("source", allow_write=False, autocommit=True) as owned_src_conn:
                _run_with_source(owned_src_conn)

        return summary
