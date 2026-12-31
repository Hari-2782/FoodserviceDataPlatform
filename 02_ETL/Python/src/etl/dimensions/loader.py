"""Transaction-safe staged UPDATE + INSERT dimension loaders (SCD1, SCD2, Hybrid SCD1+2).

Follows Approved Decision #10 (no unprotected MERGE):
  - One explicit transaction per dimension.
  - Sentinel rows (-1 Unknown, -2 Not Applicable) are verified and never mutated.
  - SCD2 uses a single BatchRun.StartedAtUtc observation timestamp per batch with
    strict half-open [EffectiveFromUtc, EffectiveToUtc) zero-length protection.
  - Inferred members (IsInferred = 1) are hydrated in place, preserving surrogate keys.
"""

from __future__ import annotations

import time
from datetime import datetime
import pyodbc
from pydantic import BaseModel, Field

from ..config import EtlSettings
from ..db import DatabaseConnectionManager, drain_cursor
from ..exceptions import DataQualityError, FatalDbError
from ..logging_config import CorrelatedLogger
from ..models import BatchRunRecord
from .dim_date import DimDateResult, ensure_dim_date

SENTINEL_UNKNOWN_KEY = -1
SENTINEL_NA_KEY = -2
SCD2_BASELINE_FROM_UTC = datetime(1900, 1, 1, 0, 0, 0)
SCD2_OPEN_END_UTC = datetime(9999, 12, 31, 23, 59, 59, 999000)


class DimensionLoadMetrics(BaseModel):
    dimension_name: str
    policy: str
    rows_inserted: int = Field(default=0, ge=0)
    rows_updated: int = Field(default=0, ge=0)
    rows_expired: int = Field(default=0, ge=0)
    rows_hydrated: int = Field(default=0, ge=0)
    duration_ms: int = Field(default=0, ge=0)


class DimensionLoadSummary(BaseModel):
    batch_id: int
    dim_date: DimDateResult
    dimensions: list[DimensionLoadMetrics] = Field(default_factory=list)
    total_inserted: int = 0
    total_updated: int = 0


class DimensionPipeline:
    """Loads DimDate and all 5 conformed identity dimensions from stg.* into dw.*."""

    def __init__(
        self,
        settings: EtlSettings,
        db_manager: DatabaseConnectionManager,
        logger: CorrelatedLogger,
    ) -> None:
        self.settings = settings
        self.db_manager = db_manager
        self.logger = logger

    def verify_sentinels(self, dw_conn: pyodbc.Connection) -> None:
        """Confirm -1 (Unknown) and -2 (Not Applicable) sentinels exist in all 5 IDENTITY dimensions."""
        checks = [
            ("[dw].[DimDistributionCentre]", "[DistributionCentreKey]"),
            ("[dw].[DimSupplier]", "[SupplierKey]"),
            ("[dw].[DimProduct]", "[ProductKey]"),
            ("[dw].[DimCustomer]", "[CustomerKey]"),
            ("[dw].[DimCarrier]", "[CarrierKey]"),
        ]
        cur = dw_conn.cursor()
        try:
            for table, key_col in checks:
                cur.execute(f"SELECT COUNT(*) FROM {table} WHERE {key_col} IN (-1, -2);")
                cnt = int(cur.fetchone()[0])
                drain_cursor(cur)
                if cnt != 2:
                    raise FatalDbError(
                        f"Missing sentinel rows (-1, -2) in {table}: found {cnt} of 2."
                    )
        finally:
            try:
                cur.close()
            except Exception:
                pass

    def _assert_no_staging_duplicates(
        self, cur: pyodbc.Cursor, *, staging_table: str, key_col: str, batch_id: int
    ) -> None:
        cur.execute(
            f"""
            SELECT COUNT(*) FROM (
                SELECT {key_col}
                FROM {staging_table}
                WHERE [BatchID] = ?
                GROUP BY {key_col}
                HAVING COUNT(*) > 1
            ) AS d;
            """,
            batch_id,
        )
        dups = int(cur.fetchone()[0])
        drain_cursor(cur)
        if dups > 0:
            raise DataQualityError(
                f"Duplicate business keys ({dups}) detected in {staging_table} for BatchID={batch_id}."
            )

    def load_dim_distribution_centre(
        self, dw_conn: pyodbc.Connection, *, batch: BatchRunRecord, commit: bool = True
    ) -> DimensionLoadMetrics:
        t0 = time.perf_counter()
        cur = dw_conn.cursor()
        try:
            self._assert_no_staging_duplicates(
                cur, staging_table="[stg].[DistributionCentre]", key_col="[CentreCode]", batch_id=batch.batch_id
            )
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @Hydrated INT = 0, @Updated INT = 0, @Inserted INT = 0;

                -- 1. Hydrate inferred stubs in place (preserve surrogate key)
                UPDATE d
                SET
                    d.[CentreName]      = COALESCE(s.[CentreName], 'Unknown'),
                    d.[City]            = COALESCE(s.[City], 'Unknown'),
                    d.[Province]        = COALESCE(s.[Province], 'Unknown'),
                    d.[Country]         = COALESCE(s.[Country], 'Unknown'),
                    d.[IsActive]        = COALESCE(s.[IsActive], 1),
                    d.[RowHash]         = s.[RowHash],
                    d.[IsInferred]      = 0,
                    d.[SourceCreatedAt] = s.[SourceCreatedAt],
                    d.[LastSeenBatchID] = ?,
                    d.[ModifiedAtUtc]   = @NowUtc
                FROM [dw].[DimDistributionCentre] AS d
                INNER JOIN [stg].[DistributionCentre] AS s
                    ON s.[CentreCode] = d.[CentreCode] AND s.[BatchID] = ?
                WHERE d.[DistributionCentreKey] > 0 AND d.[IsInferred] = 1;
                SET @Hydrated = @@ROWCOUNT;

                -- 2. SCD1 update changed attributes
                UPDATE d
                SET
                    d.[CentreName]      = COALESCE(s.[CentreName], 'Unknown'),
                    d.[City]            = COALESCE(s.[City], 'Unknown'),
                    d.[Province]        = COALESCE(s.[Province], 'Unknown'),
                    d.[Country]         = COALESCE(s.[Country], 'Unknown'),
                    d.[IsActive]        = COALESCE(s.[IsActive], 1),
                    d.[RowHash]         = s.[RowHash],
                    d.[SourceCreatedAt] = s.[SourceCreatedAt],
                    d.[LastSeenBatchID] = ?,
                    d.[ModifiedAtUtc]   = @NowUtc
                FROM [dw].[DimDistributionCentre] AS d
                INNER JOIN [stg].[DistributionCentre] AS s
                    ON s.[CentreCode] = d.[CentreCode] AND s.[BatchID] = ?
                WHERE d.[DistributionCentreKey] > 0
                  AND d.[IsInferred] = 0
                  AND d.[RowHash] <> s.[RowHash];
                SET @Updated = @@ROWCOUNT;

                -- 3. Touch LastSeenBatchID on unchanged rows
                UPDATE d
                SET d.[LastSeenBatchID] = ?
                FROM [dw].[DimDistributionCentre] AS d
                INNER JOIN [stg].[DistributionCentre] AS s
                    ON s.[CentreCode] = d.[CentreCode] AND s.[BatchID] = ?
                WHERE d.[DistributionCentreKey] > 0 AND d.[LastSeenBatchID] <> ?;

                -- 4. Insert new members
                INSERT INTO [dw].[DimDistributionCentre]
                (
                    [CentreCode], [CentreName], [City], [Province], [Country],
                    [IsActive], [RowHash], [IsInferred], [SourceCreatedAt],
                    [LastSeenBatchID], [CreatedAtUtc], [ModifiedAtUtc]
                )
                SELECT
                    s.[CentreCode],
                    COALESCE(s.[CentreName], 'Unknown'),
                    COALESCE(s.[City], 'Unknown'),
                    COALESCE(s.[Province], 'Unknown'),
                    COALESCE(s.[Country], 'Unknown'),
                    COALESCE(s.[IsActive], 1),
                    s.[RowHash],
                    0,
                    s.[SourceCreatedAt],
                    ?,
                    @NowUtc,
                    @NowUtc
                FROM [stg].[DistributionCentre] AS s
                WHERE s.[BatchID] = ?
                  AND s.[CentreCode] IS NOT NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM [dw].[DimDistributionCentre] AS d
                      WHERE d.[CentreCode] = s.[CentreCode]
                  );
                SET @Inserted = @@ROWCOUNT;

                SELECT @Inserted, @Updated, @Hydrated;
                """,
                batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id,
            )
            ins, upd, hyd = cur.fetchone()
            drain_cursor(cur)
            if commit:
                dw_conn.commit()
        except Exception:
            if commit:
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

        return DimensionLoadMetrics(
            dimension_name="DimDistributionCentre",
            policy="SCD1",
            rows_inserted=int(ins),
            rows_updated=int(upd),
            rows_hydrated=int(hyd),
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def load_dim_supplier(
        self, dw_conn: pyodbc.Connection, *, batch: BatchRunRecord, commit: bool = True
    ) -> DimensionLoadMetrics:
        t0 = time.perf_counter()
        cur = dw_conn.cursor()
        try:
            self._assert_no_staging_duplicates(
                cur, staging_table="[stg].[Supplier]", key_col="[SupplierCode]", batch_id=batch.batch_id
            )
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @Hydrated INT = 0, @Updated INT = 0, @Inserted INT = 0;

                UPDATE d
                SET
                    d.[SupplierName]    = COALESCE(s.[SupplierName], 'Unknown'),
                    d.[ContactEmail]    = s.[ContactEmail],
                    d.[Phone]           = s.[Phone],
                    d.[Country]         = COALESCE(s.[Country], 'Unknown'),
                    d.[IsActive]        = COALESCE(s.[IsActive], 1),
                    d.[RowHash]         = s.[RowHash],
                    d.[IsInferred]      = 0,
                    d.[SourceCreatedAt] = s.[SourceCreatedAt],
                    d.[LastSeenBatchID] = ?,
                    d.[ModifiedAtUtc]   = @NowUtc
                FROM [dw].[DimSupplier] AS d
                INNER JOIN [stg].[Supplier] AS s
                    ON s.[SupplierCode] = d.[SupplierCode] AND s.[BatchID] = ?
                WHERE d.[SupplierKey] > 0 AND d.[IsInferred] = 1;
                SET @Hydrated = @@ROWCOUNT;

                UPDATE d
                SET
                    d.[SupplierName]    = COALESCE(s.[SupplierName], 'Unknown'),
                    d.[ContactEmail]    = s.[ContactEmail],
                    d.[Phone]           = s.[Phone],
                    d.[Country]         = COALESCE(s.[Country], 'Unknown'),
                    d.[IsActive]        = COALESCE(s.[IsActive], 1),
                    d.[RowHash]         = s.[RowHash],
                    d.[SourceCreatedAt] = s.[SourceCreatedAt],
                    d.[LastSeenBatchID] = ?,
                    d.[ModifiedAtUtc]   = @NowUtc
                FROM [dw].[DimSupplier] AS d
                INNER JOIN [stg].[Supplier] AS s
                    ON s.[SupplierCode] = d.[SupplierCode] AND s.[BatchID] = ?
                WHERE d.[SupplierKey] > 0
                  AND d.[IsInferred] = 0
                  AND d.[RowHash] <> s.[RowHash];
                SET @Updated = @@ROWCOUNT;

                UPDATE d
                SET d.[LastSeenBatchID] = ?
                FROM [dw].[DimSupplier] AS d
                INNER JOIN [stg].[Supplier] AS s
                    ON s.[SupplierCode] = d.[SupplierCode] AND s.[BatchID] = ?
                WHERE d.[SupplierKey] > 0 AND d.[LastSeenBatchID] <> ?;

                INSERT INTO [dw].[DimSupplier]
                (
                    [SupplierCode], [SupplierName], [ContactEmail], [Phone], [Country],
                    [IsActive], [RowHash], [IsInferred], [SourceCreatedAt],
                    [LastSeenBatchID], [CreatedAtUtc], [ModifiedAtUtc]
                )
                SELECT
                    s.[SupplierCode],
                    COALESCE(s.[SupplierName], 'Unknown'),
                    s.[ContactEmail],
                    s.[Phone],
                    COALESCE(s.[Country], 'Unknown'),
                    COALESCE(s.[IsActive], 1),
                    s.[RowHash],
                    0,
                    s.[SourceCreatedAt],
                    ?,
                    @NowUtc,
                    @NowUtc
                FROM [stg].[Supplier] AS s
                WHERE s.[BatchID] = ?
                  AND s.[SupplierCode] IS NOT NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM [dw].[DimSupplier] AS d
                      WHERE d.[SupplierCode] = s.[SupplierCode]
                  );
                SET @Inserted = @@ROWCOUNT;

                SELECT @Inserted, @Updated, @Hydrated;
                """,
                batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id,
            )
            ins, upd, hyd = cur.fetchone()
            drain_cursor(cur)
            if commit:
                dw_conn.commit()
        except Exception:
            if commit:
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

        return DimensionLoadMetrics(
            dimension_name="DimSupplier",
            policy="SCD1",
            rows_inserted=int(ins),
            rows_updated=int(upd),
            rows_hydrated=int(hyd),
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def load_dim_carrier(
        self, dw_conn: pyodbc.Connection, *, batch: BatchRunRecord, commit: bool = True
    ) -> DimensionLoadMetrics:
        t0 = time.perf_counter()
        cur = dw_conn.cursor()
        try:
            self._assert_no_staging_duplicates(
                cur, staging_table="[stg].[Carrier]", key_col="[CarrierCode]", batch_id=batch.batch_id
            )
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @Hydrated INT = 0, @Updated INT = 0, @Inserted INT = 0;

                UPDATE d
                SET
                    d.[CarrierName]         = COALESCE(s.[CarrierName], 'Unknown'),
                    d.[CarrierType]         = COALESCE(s.[CarrierType], 'Unknown'),
                    d.[IsActive]            = COALESCE(s.[IsActive], 1),
                    d.[RowHash]             = s.[RowHash],
                    d.[IsInferred]          = 0,
                    d.[SourceModifiedAtUtc] = s.[SourceModifiedAtUtc],
                    d.[LastSeenBatchID]     = ?,
                    d.[ModifiedAtUtc]       = @NowUtc
                FROM [dw].[DimCarrier] AS d
                INNER JOIN [stg].[Carrier] AS s
                    ON s.[CarrierCode] = d.[CarrierCode] AND s.[BatchID] = ?
                WHERE d.[CarrierKey] > 0 AND d.[IsInferred] = 1;
                SET @Hydrated = @@ROWCOUNT;

                UPDATE d
                SET
                    d.[CarrierName]         = COALESCE(s.[CarrierName], 'Unknown'),
                    d.[CarrierType]         = COALESCE(s.[CarrierType], 'Unknown'),
                    d.[IsActive]            = COALESCE(s.[IsActive], 1),
                    d.[RowHash]             = s.[RowHash],
                    d.[SourceModifiedAtUtc] = s.[SourceModifiedAtUtc],
                    d.[LastSeenBatchID]     = ?,
                    d.[ModifiedAtUtc]       = @NowUtc
                FROM [dw].[DimCarrier] AS d
                INNER JOIN [stg].[Carrier] AS s
                    ON s.[CarrierCode] = d.[CarrierCode] AND s.[BatchID] = ?
                WHERE d.[CarrierKey] > 0
                  AND d.[IsInferred] = 0
                  AND d.[RowHash] <> s.[RowHash];
                SET @Updated = @@ROWCOUNT;

                UPDATE d
                SET d.[LastSeenBatchID] = ?
                FROM [dw].[DimCarrier] AS d
                INNER JOIN [stg].[Carrier] AS s
                    ON s.[CarrierCode] = d.[CarrierCode] AND s.[BatchID] = ?
                WHERE d.[CarrierKey] > 0 AND d.[LastSeenBatchID] <> ?;

                INSERT INTO [dw].[DimCarrier]
                (
                    [CarrierCode], [CarrierName], [CarrierType], [IsActive],
                    [RowHash], [IsInferred], [SourceModifiedAtUtc],
                    [LastSeenBatchID], [CreatedAtUtc], [ModifiedAtUtc]
                )
                SELECT
                    s.[CarrierCode],
                    COALESCE(s.[CarrierName], 'Unknown'),
                    COALESCE(s.[CarrierType], 'Unknown'),
                    COALESCE(s.[IsActive], 1),
                    s.[RowHash],
                    0,
                    s.[SourceModifiedAtUtc],
                    ?,
                    @NowUtc,
                    @NowUtc
                FROM [stg].[Carrier] AS s
                WHERE s.[BatchID] = ?
                  AND s.[CarrierCode] IS NOT NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM [dw].[DimCarrier] AS d
                      WHERE d.[CarrierCode] = s.[CarrierCode]
                  );
                SET @Inserted = @@ROWCOUNT;

                SELECT @Inserted, @Updated, @Hydrated;
                """,
                batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id,
            )
            ins, upd, hyd = cur.fetchone()
            drain_cursor(cur)
            if commit:
                dw_conn.commit()
        except Exception:
            if commit:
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

        return DimensionLoadMetrics(
            dimension_name="DimCarrier",
            policy="SCD1",
            rows_inserted=int(ins),
            rows_updated=int(upd),
            rows_hydrated=int(hyd),
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def load_dim_product_scd2(
        self, dw_conn: pyodbc.Connection, *, batch: BatchRunRecord, commit: bool = True
    ) -> DimensionLoadMetrics:
        """SCD Type 2 loader for dw.DimProduct using single BatchRun.StartedAtUtc observation time."""
        t0 = time.perf_counter()
        cur = dw_conn.cursor()
        try:
            self._assert_no_staging_duplicates(
                cur, staging_table="[stg].[Product]", key_col="[ProductCode]", batch_id=batch.batch_id
            )
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @BatchObsUtc DATETIME2(3) = ?;
                DECLARE @MaxFromUtc DATETIME2(3);
                SELECT @MaxFromUtc = MAX([EffectiveFromUtc])
                FROM [dw].[DimProduct]
                WHERE [ProductKey] > 0 AND [IsCurrent] = 1;

                -- Guarantee strict half-open interval (EffectiveToUtc > EffectiveFromUtc) even on back-to-back runs
                DECLARE @ChangeUtc DATETIME2(3) = CASE
                    WHEN @MaxFromUtc IS NOT NULL AND @BatchObsUtc <= @MaxFromUtc
                    THEN DATEADD(MILLISECOND, 1, @MaxFromUtc)
                    ELSE @BatchObsUtc
                END;

                DECLARE @Hydrated INT = 0, @Expired INT = 0, @Inserted INT = 0;

                -- 1. Hydrate inferred stubs in place (same surrogate key)
                UPDATE d
                SET
                    d.[ProductName]         = COALESCE(s.[ProductName], 'Unknown'),
                    d.[CategoryCode]        = COALESCE(s.[CategoryCode], 'UNK'),
                    d.[CategoryName]        = COALESCE(s.[CategoryName], 'Unknown'),
                    d.[ParentCategoryCode]  = COALESCE(s.[ParentCategoryCode], 'N/A'),
                    d.[ParentCategoryName]  = COALESCE(s.[ParentCategoryName], 'None'),
                    d.[PrimarySupplierCode] = COALESCE(s.[PrimarySupplierCode], 'UNK'),
                    d.[PrimarySupplierName] = COALESCE(s.[PrimarySupplierName], 'Unknown'),
                    d.[UnitOfMeasure]       = COALESCE(s.[UnitOfMeasure], 'EA'),
                    d.[UnitCost]            = COALESCE(s.[UnitCost], 0.0000),
                    d.[UnitPrice]           = COALESCE(s.[UnitPrice], 0.0000),
                    d.[IsPerishable]        = COALESCE(s.[IsPerishable], 0),
                    d.[IsActive]            = COALESCE(s.[IsActive], 1),
                    d.[RowHash]             = s.[RowHash],
                    d.[IsInferred]          = 0,
                    d.[SourceCreatedAt]     = s.[SourceCreatedAt],
                    d.[LastSeenBatchID]     = ?,
                    d.[ModifiedAtUtc]       = @NowUtc
                FROM [dw].[DimProduct] AS d
                INNER JOIN [stg].[Product] AS s
                    ON s.[ProductCode] = d.[ProductCode] AND s.[BatchID] = ?
                WHERE d.[ProductKey] > 0 AND d.[IsCurrent] = 1 AND d.[IsInferred] = 1;
                SET @Hydrated = @@ROWCOUNT;

                -- 2. Expire changed current rows at @ChangeUtc (half-open interval end)
                UPDATE d
                SET
                    d.[EffectiveToUtc] = @ChangeUtc,
                    d.[IsCurrent]      = 0,
                    d.[ModifiedAtUtc]  = @NowUtc
                FROM [dw].[DimProduct] AS d
                INNER JOIN [stg].[Product] AS s
                    ON s.[ProductCode] = d.[ProductCode] AND s.[BatchID] = ?
                WHERE d.[ProductKey] > 0
                  AND d.[IsCurrent] = 1
                  AND d.[IsInferred] = 0
                  AND d.[RowHash] <> s.[RowHash];
                SET @Expired = @@ROWCOUNT;

                -- 3. Touch LastSeenBatchID on unchanged current rows
                UPDATE d
                SET d.[LastSeenBatchID] = ?
                FROM [dw].[DimProduct] AS d
                INNER JOIN [stg].[Product] AS s
                    ON s.[ProductCode] = d.[ProductCode] AND s.[BatchID] = ?
                WHERE d.[ProductKey] > 0 AND d.[IsCurrent] = 1 AND d.[LastSeenBatchID] <> ?;

                -- 4. Insert baseline new members (EffectiveFromUtc = 1900-01-01) and new versions (EffectiveFromUtc = @ChangeUtc)
                INSERT INTO [dw].[DimProduct]
                (
                    [ProductCode], [ProductName], [CategoryCode], [CategoryName],
                    [ParentCategoryCode], [ParentCategoryName],
                    [PrimarySupplierCode], [PrimarySupplierName],
                    [UnitOfMeasure], [UnitCost], [UnitPrice], [IsPerishable], [IsActive],
                    [RowHash], [EffectiveFromUtc], [EffectiveToUtc], [IsCurrent], [IsInferred],
                    [SourceCreatedAt], [LastSeenBatchID], [CreatedAtUtc], [ModifiedAtUtc]
                )
                SELECT
                    s.[ProductCode],
                    COALESCE(s.[ProductName], 'Unknown'),
                    COALESCE(s.[CategoryCode], 'UNK'),
                    COALESCE(s.[CategoryName], 'Unknown'),
                    COALESCE(s.[ParentCategoryCode], 'N/A'),
                    COALESCE(s.[ParentCategoryName], 'None'),
                    COALESCE(s.[PrimarySupplierCode], 'UNK'),
                    COALESCE(s.[PrimarySupplierName], 'Unknown'),
                    COALESCE(s.[UnitOfMeasure], 'EA'),
                    COALESCE(s.[UnitCost], 0.0000),
                    COALESCE(s.[UnitPrice], 0.0000),
                    COALESCE(s.[IsPerishable], 0),
                    COALESCE(s.[IsActive], 1),
                    s.[RowHash],
                    CASE WHEN EXISTS (
                        SELECT 1 FROM [dw].[DimProduct] AS prior_v
                        WHERE prior_v.[ProductCode] = s.[ProductCode]
                    ) THEN @ChangeUtc ELSE CAST('1900-01-01T00:00:00.000' AS DATETIME2(3)) END,
                    CAST('9999-12-31T23:59:59.999' AS DATETIME2(3)),
                    1,
                    0,
                    s.[SourceCreatedAt],
                    ?,
                    @NowUtc,
                    @NowUtc
                FROM [stg].[Product] AS s
                WHERE s.[BatchID] = ?
                  AND s.[ProductCode] IS NOT NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM [dw].[DimProduct] AS d
                      WHERE d.[ProductCode] = s.[ProductCode] AND d.[IsCurrent] = 1
                  );
                SET @Inserted = @@ROWCOUNT;

                SELECT @Inserted, @Expired, @Hydrated;
                """,
                batch.started_at_utc,
                batch.batch_id, batch.batch_id,
                batch.batch_id,
                batch.batch_id, batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id,
            )
            ins, exp, hyd = cur.fetchone()
            drain_cursor(cur)
            if commit:
                dw_conn.commit()
        except Exception:
            if commit:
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

        return DimensionLoadMetrics(
            dimension_name="DimProduct",
            policy="SCD2",
            rows_inserted=int(ins),
            rows_expired=int(exp),
            rows_hydrated=int(hyd),
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def load_dim_customer_hybrid(
        self, dw_conn: pyodbc.Connection, *, batch: BatchRunRecord, commit: bool = True
    ) -> DimensionLoadMetrics:
        """Hybrid SCD Type 1 (CustomerName/Email/Phone across all versions) + SCD Type 2 loader."""
        t0 = time.perf_counter()
        cur = dw_conn.cursor()
        try:
            self._assert_no_staging_duplicates(
                cur, staging_table="[stg].[Customer]", key_col="[CustomerCode]", batch_id=batch.batch_id
            )
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @BatchObsUtc DATETIME2(3) = ?;
                DECLARE @MaxFromUtc DATETIME2(3);
                SELECT @MaxFromUtc = MAX([EffectiveFromUtc])
                FROM [dw].[DimCustomer]
                WHERE [CustomerKey] > 0 AND [IsCurrent] = 1;

                DECLARE @ChangeUtc DATETIME2(3) = CASE
                    WHEN @MaxFromUtc IS NOT NULL AND @BatchObsUtc <= @MaxFromUtc
                    THEN DATEADD(MILLISECOND, 1, @MaxFromUtc)
                    ELSE @BatchObsUtc
                END;

                DECLARE @Hydrated INT = 0, @Scd1Updated INT = 0, @Expired INT = 0, @Inserted INT = 0;

                -- 1. Hydrate inferred stubs in place (same surrogate key)
                UPDATE d
                SET
                    d.[CustomerName]    = COALESCE(s.[CustomerName], 'Unknown'),
                    d.[Email]           = s.[Email],
                    d.[Phone]           = s.[Phone],
                    d.[CustomerType]    = COALESCE(s.[CustomerType], 'Unknown'),
                    d.[City]            = COALESCE(s.[City], 'Unknown'),
                    d.[Province]        = COALESCE(s.[Province], 'Unknown'),
                    d.[HomeCentreCode]  = COALESCE(s.[HomeCentreCode], 'UNK'),
                    d.[HomeCentreName]  = COALESCE(s.[HomeCentreName], 'Unknown'),
                    d.[IsActive]        = COALESCE(s.[IsActive], 1),
                    d.[RowHashScd1]     = s.[RowHashScd1],
                    d.[RowHashScd2]     = s.[RowHashScd2],
                    d.[IsInferred]      = 0,
                    d.[SourceCreatedAt] = s.[SourceCreatedAt],
                    d.[LastSeenBatchID] = ?,
                    d.[ModifiedAtUtc]   = @NowUtc
                FROM [dw].[DimCustomer] AS d
                INNER JOIN [stg].[Customer] AS s
                    ON s.[CustomerCode] = d.[CustomerCode] AND s.[BatchID] = ?
                WHERE d.[CustomerKey] > 0 AND d.[IsCurrent] = 1 AND d.[IsInferred] = 1;
                SET @Hydrated = @@ROWCOUNT;

                -- 2. SCD Type 1 in-place update across ALL versions (current + historical)
                UPDATE d
                SET
                    d.[CustomerName]    = COALESCE(s.[CustomerName], 'Unknown'),
                    d.[Email]           = s.[Email],
                    d.[Phone]           = s.[Phone],
                    d.[RowHashScd1]     = s.[RowHashScd1],
                    d.[ModifiedAtUtc]   = @NowUtc
                FROM [dw].[DimCustomer] AS d
                INNER JOIN [stg].[Customer] AS s
                    ON s.[CustomerCode] = d.[CustomerCode] AND s.[BatchID] = ?
                WHERE d.[CustomerKey] > 0
                  AND d.[IsInferred] = 0
                  AND d.[RowHashScd1] <> s.[RowHashScd1];
                SET @Scd1Updated = @@ROWCOUNT;

                -- 3. SCD Type 2 expire changed current rows at @ChangeUtc
                UPDATE d
                SET
                    d.[EffectiveToUtc] = @ChangeUtc,
                    d.[IsCurrent]      = 0,
                    d.[ModifiedAtUtc]  = @NowUtc
                FROM [dw].[DimCustomer] AS d
                INNER JOIN [stg].[Customer] AS s
                    ON s.[CustomerCode] = d.[CustomerCode] AND s.[BatchID] = ?
                WHERE d.[CustomerKey] > 0
                  AND d.[IsCurrent] = 1
                  AND d.[IsInferred] = 0
                  AND d.[RowHashScd2] <> s.[RowHashScd2];
                SET @Expired = @@ROWCOUNT;

                -- 4. Touch LastSeenBatchID on unchanged current rows
                UPDATE d
                SET d.[LastSeenBatchID] = ?
                FROM [dw].[DimCustomer] AS d
                INNER JOIN [stg].[Customer] AS s
                    ON s.[CustomerCode] = d.[CustomerCode] AND s.[BatchID] = ?
                WHERE d.[CustomerKey] > 0 AND d.[IsCurrent] = 1 AND d.[LastSeenBatchID] <> ?;

                -- 5. Insert baseline new members and new SCD2 versions
                INSERT INTO [dw].[DimCustomer]
                (
                    [CustomerCode], [CustomerName], [Email], [Phone],
                    [CustomerType], [City], [Province], [HomeCentreCode], [HomeCentreName],
                    [IsActive], [RowHashScd1], [RowHashScd2],
                    [EffectiveFromUtc], [EffectiveToUtc], [IsCurrent], [IsInferred],
                    [SourceCreatedAt], [LastSeenBatchID], [CreatedAtUtc], [ModifiedAtUtc]
                )
                SELECT
                    s.[CustomerCode],
                    COALESCE(s.[CustomerName], 'Unknown'),
                    s.[Email],
                    s.[Phone],
                    COALESCE(s.[CustomerType], 'Unknown'),
                    COALESCE(s.[City], 'Unknown'),
                    COALESCE(s.[Province], 'Unknown'),
                    COALESCE(s.[HomeCentreCode], 'UNK'),
                    COALESCE(s.[HomeCentreName], 'Unknown'),
                    COALESCE(s.[IsActive], 1),
                    s.[RowHashScd1],
                    s.[RowHashScd2],
                    CASE WHEN EXISTS (
                        SELECT 1 FROM [dw].[DimCustomer] AS prior_v
                        WHERE prior_v.[CustomerCode] = s.[CustomerCode]
                    ) THEN @ChangeUtc ELSE CAST('1900-01-01T00:00:00.000' AS DATETIME2(3)) END,
                    CAST('9999-12-31T23:59:59.999' AS DATETIME2(3)),
                    1,
                    0,
                    s.[SourceCreatedAt],
                    ?,
                    @NowUtc,
                    @NowUtc
                FROM [stg].[Customer] AS s
                WHERE s.[BatchID] = ?
                  AND s.[CustomerCode] IS NOT NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM [dw].[DimCustomer] AS d
                      WHERE d.[CustomerCode] = s.[CustomerCode] AND d.[IsCurrent] = 1
                  );
                SET @Inserted = @@ROWCOUNT;

                SELECT @Inserted, @Scd1Updated, @Expired, @Hydrated;
                """,
                batch.started_at_utc,
                batch.batch_id, batch.batch_id,
                batch.batch_id,
                batch.batch_id,
                batch.batch_id, batch.batch_id, batch.batch_id,
                batch.batch_id, batch.batch_id,
            )
            ins, upd, exp, hyd = cur.fetchone()
            drain_cursor(cur)
            if commit:
                dw_conn.commit()
        except Exception:
            if commit:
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

        return DimensionLoadMetrics(
            dimension_name="DimCustomer",
            policy="HYBRID_SCD1_SCD2",
            rows_inserted=int(ins),
            rows_updated=int(upd),
            rows_expired=int(exp),
            rows_hydrated=int(hyd),
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def ensure_inferred_product(
        self, dw_conn: pyodbc.Connection, *, product_code: str, batch_id: int
    ) -> int:
        """Create or retrieve an inferred stub in dw.DimProduct for late-arriving facts."""
        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @Key INT;
                SELECT @Key = [ProductKey]
                FROM [dw].[DimProduct]
                WHERE [ProductCode] = ? AND [IsCurrent] = 1;

                IF @Key IS NULL
                BEGIN
                    INSERT INTO [dw].[DimProduct]
                    (
                        [ProductCode], [ProductName], [CategoryCode], [CategoryName],
                        [ParentCategoryCode], [ParentCategoryName],
                        [PrimarySupplierCode], [PrimarySupplierName],
                        [UnitOfMeasure], [UnitCost], [UnitPrice], [IsPerishable], [IsActive],
                        [RowHash], [EffectiveFromUtc], [EffectiveToUtc], [IsCurrent], [IsInferred],
                        [LastSeenBatchID]
                    )
                    VALUES
                    (
                        ?, 'Inferred Product', 'UNK', 'Unknown', 'N/A', 'None',
                        'UNK', 'Unknown', 'EA', 0.0000, 0.0000, 0, 1,
                        0x00, '1900-01-01T00:00:00.000', '9999-12-31T23:59:59.999', 1, 1, ?
                    );
                    SET @Key = CAST(SCOPE_IDENTITY() AS INT);
                END;
                SELECT @Key;
                """,
                product_code,
                product_code,
                batch_id,
            )
            key = int(cur.fetchone()[0])
            drain_cursor(cur)
            dw_conn.commit()
            return key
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

    def lookup_scd2_product_key(
        self, dw_conn: pyodbc.Connection, *, product_code: str, as_of_utc: datetime
    ) -> int:
        """Resolve historical ProductKey using half-open [EffectiveFromUtc, EffectiveToUtc) lookup."""
        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SELECT TOP 1 [ProductKey]
                FROM [dw].[DimProduct]
                WHERE [ProductCode] = ?
                  AND [EffectiveFromUtc] <= ?
                  AND ? < [EffectiveToUtc]
                ORDER BY [EffectiveFromUtc] DESC;
                """,
                product_code,
                as_of_utc,
                as_of_utc,
            )
            row = cur.fetchone()
            drain_cursor(cur)
            return int(row[0]) if row else SENTINEL_UNKNOWN_KEY
        finally:
            try:
                cur.close()
            except Exception:
                pass

    def load_all_dimensions(
        self,
        *,
        batch: BatchRunRecord,
        dw_conn: pyodbc.Connection | None = None,
        commit: bool = True,
    ) -> DimensionLoadSummary:
        """Execute DimDate + sentinel verification + all 5 dimensions in dependency order.

        When dw_conn is provided with commit=False, participates in the caller's single
        atomic DW publication transaction with zero inner commits.
        """
        def _run_on_conn(conn: pyodbc.Connection) -> tuple[DimDateResult, list[DimensionLoadMetrics]]:
            dd = ensure_dim_date(conn, commit=commit)
            self.verify_sentinels(conn)
            ms = [
                self.load_dim_distribution_centre(conn, batch=batch, commit=commit),
                self.load_dim_supplier(conn, batch=batch, commit=commit),
                self.load_dim_carrier(conn, batch=batch, commit=commit),
                self.load_dim_product_scd2(conn, batch=batch, commit=commit),
                self.load_dim_customer_hybrid(conn, batch=batch, commit=commit),
            ]
            return dd, ms

        if dw_conn is not None:
            dim_date_res, metrics = _run_on_conn(dw_conn)
        else:
            with self.db_manager.connect("dw", allow_write=True, autocommit=False) as owned_conn:
                dim_date_res, metrics = _run_on_conn(owned_conn)

        summary = DimensionLoadSummary(
            batch_id=batch.batch_id,
            dim_date=dim_date_res,
            dimensions=metrics,
            total_inserted=sum(m.rows_inserted for m in metrics),
            total_updated=sum(m.rows_updated + m.rows_hydrated for m in metrics),
        )
        self.logger.info(
            "Completed all Phase 8B.4 dimension loads.",
            step="DIMENSIONS",
            batch_id=batch.batch_id,
            total_inserted=summary.total_inserted,
            total_updated=summary.total_updated,
        )
        return summary
