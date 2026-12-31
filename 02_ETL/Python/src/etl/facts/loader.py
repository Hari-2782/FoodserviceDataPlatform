"""Transaction-safe staged UPDATE + INSERT fact loaders for all 5 dw.Fact* tables.

Execution order:
  1. dw.FactPurchase
  2. dw.FactPurchaseReceipt
  3. dw.FactSales
  4. dw.FactDelivery (with 5-rule KPI precedence, Sri Lanka timezone, nullable ShortQuantity, quarantine)
  5. dw.FactInventoryTransaction (append-only ledger)
"""

from __future__ import annotations

import json
import time
import pyodbc
from pydantic import BaseModel, Field

from ..config import EtlSettings
from ..control.repository import ControlRepository
from ..db import DatabaseConnectionManager, drain_cursor
from ..logging_config import CorrelatedLogger
from ..models import BatchRunRecord, QuarantineRecord


class FactLoadMetrics(BaseModel):
    fact_name: str
    rows_inserted: int = Field(default=0, ge=0)
    rows_updated: int = Field(default=0, ge=0)
    rows_quarantined: int = Field(default=0, ge=0)
    duration_ms: int = Field(default=0, ge=0)


class FactLoadSummary(BaseModel):
    batch_id: int
    facts: list[FactLoadMetrics] = Field(default_factory=list)
    total_inserted: int = 0
    total_updated: int = 0
    total_quarantined: int = 0


class FactPipeline:
    """Loads all 5 fact tables from BatchID-scoped stg.* tables using staged UPDATE + INSERT."""

    def __init__(
        self,
        settings: EtlSettings,
        db_manager: DatabaseConnectionManager,
        control_repo: ControlRepository,
        logger: CorrelatedLogger,
    ) -> None:
        self.settings = settings
        self.db_manager = db_manager
        self.control_repo = control_repo
        self.logger = logger

    def load_fact_purchase(
        self, dw_conn: pyodbc.Connection, *, batch: BatchRunRecord, commit: bool = True
    ) -> FactLoadMetrics:
        t0 = time.perf_counter()
        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @BatchID BIGINT = ?;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @Updated INT = 0, @Inserted INT = 0;

                ;WITH OrderNet AS (
                    SELECT
                        [PurchaseOrderID],
                        SUM([NetLineTotal]) AS [OrderNetSum],
                        MAX([PurchaseOrderLineID]) AS [MaxLineID]
                    FROM [stg].[PurchaseOrderLine]
                    WHERE [BatchID] = @BatchID
                    GROUP BY [PurchaseOrderID]
                ),
                BaseTax AS (
                    SELECT
                        s.*,
                        CASE
                            WHEN onet.[OrderNetSum] IS NULL OR onet.[OrderNetSum] = 0 OR COALESCE(s.[HeaderTaxTotalAmount], 0) = 0
                                THEN CAST(0.0000 AS DECIMAL(19,4))
                            ELSE CAST(ROUND(s.[HeaderTaxTotalAmount] * s.[NetLineTotal] / onet.[OrderNetSum], 4) AS DECIMAL(19,4))
                        END AS [RawTax],
                        onet.[MaxLineID]
                    FROM [stg].[PurchaseOrderLine] AS s
                    INNER JOIN OrderNet AS onet ON onet.[PurchaseOrderID] = s.[PurchaseOrderID]
                    WHERE s.[BatchID] = @BatchID
                ),
                TaxResidual AS (
                    SELECT
                        [PurchaseOrderID],
                        COALESCE(MAX([HeaderTaxTotalAmount]), 0) - SUM([RawTax]) AS [Residual]
                    FROM BaseTax
                    GROUP BY [PurchaseOrderID]
                ),
                Resolved AS (
                    SELECT
                        CONVERT(INT, CONVERT(CHAR(8), bt.[OrderDate], 112))            AS [OrderDateKey],
                        COALESCE(CONVERT(INT, CONVERT(CHAR(8), bt.[ExpectedDeliveryDate], 112)), 99991231) AS [ExpectedDeliveryDateKey],
                        COALESCE(sup.[SupplierKey], -1)                                AS [SupplierKey],
                        COALESCE(prod.[ProductKey], -1)                                AS [ProductKey],
                        COALESCE(dc.[DistributionCentreKey], -1)                       AS [DistributionCentreKey],
                        bt.[SourceSystemCode],
                        bt.[PurchaseOrderID],
                        bt.[PurchaseOrderLineID],
                        bt.[PurchaseOrderNumber],
                        bt.[SourcePurchaseOrderID],
                        bt.[SourcePurchaseOrderLineID],
                        bt.[LineNumber],
                        bt.[OrderStatus],
                        bt.[CurrencyCode],
                        bt.[IsOrderDeleted],
                        bt.[IsLineDeleted],
                        bt.[OrderedQuantity],
                        bt.[UnitCost],
                        bt.[DiscountRate],
                        bt.[DiscountAmount],
                        bt.[GrossLineAmount],
                        bt.[NetLineTotal],
                        CASE WHEN bt.[PurchaseOrderLineID] = bt.[MaxLineID]
                             THEN bt.[RawTax] + tr.[Residual]
                             ELSE bt.[RawTax] END                                      AS [AllocatedTaxAmount],
                        bt.[NetLineTotal] + CASE WHEN bt.[PurchaseOrderLineID] = bt.[MaxLineID]
                             THEN bt.[RawTax] + tr.[Residual]
                             ELSE bt.[RawTax] END                                      AS [LineTotalWithTax],
                        bt.[RowHash]
                    FROM BaseTax AS bt
                    INNER JOIN TaxResidual AS tr ON tr.[PurchaseOrderID] = bt.[PurchaseOrderID]
                    LEFT JOIN [dw].[DimSupplier] AS sup
                        ON sup.[SupplierCode] = bt.[SupplierCode] AND sup.[SupplierKey] > 0
                    LEFT JOIN [dw].[DimDistributionCentre] AS dc
                        ON dc.[CentreCode] = bt.[OrderCentreCode] AND dc.[DistributionCentreKey] > 0
                    OUTER APPLY (
                        SELECT TOP 1 p.[ProductKey]
                        FROM [dw].[DimProduct] AS p
                        WHERE p.[ProductCode] = bt.[ProductCode]
                          AND p.[ProductKey] > 0
                          AND p.[EffectiveFromUtc] <= CAST(bt.[OrderDate] AS DATETIME2(3))
                          AND CAST(bt.[OrderDate] AS DATETIME2(3)) < p.[EffectiveToUtc]
                        ORDER BY p.[EffectiveFromUtc] DESC
                    ) AS prod
                )
                SELECT * INTO #ResolvedPurchase FROM Resolved;

                UPDATE f
                SET
                    f.[OrderDateKey]            = r.[OrderDateKey],
                    f.[ExpectedDeliveryDateKey] = r.[ExpectedDeliveryDateKey],
                    f.[SupplierKey]             = r.[SupplierKey],
                    f.[ProductKey]              = r.[ProductKey],
                    f.[DistributionCentreKey]   = r.[DistributionCentreKey],
                    f.[OrderStatus]             = r.[OrderStatus],
                    f.[CurrencyCode]            = r.[CurrencyCode],
                    f.[IsOrderDeleted]          = r.[IsOrderDeleted],
                    f.[IsLineDeleted]           = r.[IsLineDeleted],
                    f.[OrderedQuantity]         = r.[OrderedQuantity],
                    f.[UnitCost]                = r.[UnitCost],
                    f.[DiscountRate]            = r.[DiscountRate],
                    f.[DiscountAmount]          = r.[DiscountAmount],
                    f.[GrossLineAmount]         = r.[GrossLineAmount],
                    f.[NetLineTotal]            = r.[NetLineTotal],
                    f.[AllocatedTaxAmount]      = r.[AllocatedTaxAmount],
                    f.[LineTotalWithTax]        = r.[LineTotalWithTax],
                    f.[RowHash]                 = r.[RowHash],
                    f.[BatchID]                 = @BatchID,
                    f.[ModifiedAtUtc]           = @NowUtc
                FROM [dw].[FactPurchase] AS f
                INNER JOIN #ResolvedPurchase AS r
                    ON r.[SourceSystemCode] = f.[SourceSystemCode]
                   AND r.[SourcePurchaseOrderLineID] = f.[SourcePurchaseOrderLineID]
                WHERE f.[RowHash] <> r.[RowHash]
                   OR f.[AllocatedTaxAmount] <> r.[AllocatedTaxAmount]
                   OR f.[LineTotalWithTax] <> r.[LineTotalWithTax]
                   OR f.[SupplierKey] <> r.[SupplierKey]
                   OR f.[ProductKey] <> r.[ProductKey]
                   OR f.[DistributionCentreKey] <> r.[DistributionCentreKey];
                SET @Updated = @@ROWCOUNT;

                INSERT INTO [dw].[FactPurchase]
                (
                    [OrderDateKey], [ExpectedDeliveryDateKey], [SupplierKey], [ProductKey], [DistributionCentreKey],
                    [SourceSystemCode], [PurchaseOrderID], [PurchaseOrderLineID], [PurchaseOrderNumber],
                    [SourcePurchaseOrderID], [SourcePurchaseOrderLineID], [LineNumber],
                    [OrderStatus], [CurrencyCode], [IsOrderDeleted], [IsLineDeleted],
                    [OrderedQuantity], [UnitCost], [DiscountRate], [DiscountAmount],
                    [GrossLineAmount], [NetLineTotal], [AllocatedTaxAmount], [LineTotalWithTax],
                    [RowHash], [BatchID], [CreatedAtUtc], [ModifiedAtUtc]
                )
                SELECT
                    r.[OrderDateKey], r.[ExpectedDeliveryDateKey], r.[SupplierKey], r.[ProductKey], r.[DistributionCentreKey],
                    r.[SourceSystemCode], r.[PurchaseOrderID], r.[PurchaseOrderLineID], r.[PurchaseOrderNumber],
                    r.[SourcePurchaseOrderID], r.[SourcePurchaseOrderLineID], r.[LineNumber],
                    r.[OrderStatus], r.[CurrencyCode], r.[IsOrderDeleted], r.[IsLineDeleted],
                    r.[OrderedQuantity], r.[UnitCost], r.[DiscountRate], r.[DiscountAmount],
                    r.[GrossLineAmount], r.[NetLineTotal], r.[AllocatedTaxAmount], r.[LineTotalWithTax],
                    r.[RowHash], @BatchID, @NowUtc, @NowUtc
                FROM #ResolvedPurchase AS r
                WHERE NOT EXISTS (
                    SELECT 1 FROM [dw].[FactPurchase] AS f
                    WHERE f.[SourceSystemCode] = r.[SourceSystemCode]
                      AND f.[SourcePurchaseOrderLineID] = r.[SourcePurchaseOrderLineID]
                );
                SET @Inserted = @@ROWCOUNT;

                DROP TABLE #ResolvedPurchase;
                SELECT @Inserted, @Updated;
                """,
                batch.batch_id,
            )
            ins, upd = cur.fetchone()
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

        return FactLoadMetrics(
            fact_name="FactPurchase",
            rows_inserted=int(ins),
            rows_updated=int(upd),
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def load_fact_purchase_receipt(
        self, dw_conn: pyodbc.Connection, *, batch: BatchRunRecord, commit: bool = True
    ) -> FactLoadMetrics:
        t0 = time.perf_counter()
        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @BatchID BIGINT = ?;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @Updated INT = 0, @Inserted INT = 0;

                SELECT
                    CONVERT(INT, CONVERT(CHAR(8), s.[ReceiptDate], 112))                           AS [ReceiptDateKey],
                    CONVERT(INT, CONVERT(CHAR(8), s.[OrderDate], 112))                             AS [OrderDateKey],
                    COALESCE(CONVERT(INT, CONVERT(CHAR(8), s.[ExpectedDeliveryDate], 112)), 99991231) AS [ExpectedDeliveryDateKey],
                    COALESCE(CONVERT(INT, CONVERT(CHAR(8), s.[ExpiryDate], 112)), 99991231)        AS [ExpiryDateKey],
                    COALESCE(sup.[SupplierKey], -1)                                                AS [SupplierKey],
                    COALESCE(prod.[ProductKey], -1)                                                AS [ProductKey],
                    COALESCE(dc.[DistributionCentreKey], -1)                                       AS [DistributionCentreKey],
                    s.[SourceSystemCode],
                    s.[PurchaseReceiptID],
                    s.[PurchaseReceiptLineID],
                    s.[PurchaseOrderID],
                    s.[PurchaseOrderLineID],
                    s.[ReceiptNumber],
                    s.[PurchaseOrderNumber],
                    s.[SourceReceiptLineID],
                    s.[LineNumber],
                    s.[LotNumber],
                    s.[ReceiptStatus],
                    s.[SupplierDeliveryNote],
                    s.[RejectionReason],
                    s.[IsReceiptDeleted],
                    s.[IsLineDeleted],
                    s.[IsOrderDeleted],
                    s.[ReceivedQuantity],
                    s.[AcceptedQuantity],
                    s.[RejectedQuantity],
                    DATEDIFF(DAY, s.[ExpectedDeliveryDate], s.[ReceiptDate])                       AS [DeliveryVarianceDays],
                    CASE WHEN s.[ReceiptDate] <= s.[ExpectedDeliveryDate] THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS [IsOnTime],
                    s.[RowHash]
                INTO #ResolvedPR
                FROM [stg].[PurchaseReceiptLine] AS s
                LEFT JOIN [dw].[DimSupplier] AS sup
                    ON sup.[SupplierCode] = s.[SupplierCode] AND sup.[SupplierKey] > 0
                LEFT JOIN [dw].[DimDistributionCentre] AS dc
                    ON dc.[CentreCode] = s.[OrderCentreCode] AND dc.[DistributionCentreKey] > 0
                OUTER APPLY (
                    SELECT TOP 1 p.[ProductKey]
                    FROM [dw].[DimProduct] AS p
                    WHERE p.[ProductCode] = s.[ProductCode]
                      AND p.[ProductKey] > 0
                      AND p.[EffectiveFromUtc] <= CAST(s.[ReceiptDate] AS DATETIME2(3))
                      AND CAST(s.[ReceiptDate] AS DATETIME2(3)) < p.[EffectiveToUtc]
                    ORDER BY p.[EffectiveFromUtc] DESC
                ) AS prod
                WHERE s.[BatchID] = @BatchID;

                UPDATE f
                SET
                    f.[ReceiptDateKey]          = r.[ReceiptDateKey],
                    f.[OrderDateKey]            = r.[OrderDateKey],
                    f.[ExpectedDeliveryDateKey] = r.[ExpectedDeliveryDateKey],
                    f.[ExpiryDateKey]           = r.[ExpiryDateKey],
                    f.[SupplierKey]             = r.[SupplierKey],
                    f.[ProductKey]              = r.[ProductKey],
                    f.[DistributionCentreKey]   = r.[DistributionCentreKey],
                    f.[LotNumber]               = r.[LotNumber],
                    f.[ReceiptStatus]           = r.[ReceiptStatus],
                    f.[SupplierDeliveryNote]    = r.[SupplierDeliveryNote],
                    f.[RejectionReason]         = r.[RejectionReason],
                    f.[IsReceiptDeleted]        = r.[IsReceiptDeleted],
                    f.[IsLineDeleted]           = r.[IsLineDeleted],
                    f.[IsOrderDeleted]          = r.[IsOrderDeleted],
                    f.[ReceivedQuantity]        = r.[ReceivedQuantity],
                    f.[AcceptedQuantity]        = r.[AcceptedQuantity],
                    f.[RejectedQuantity]        = r.[RejectedQuantity],
                    f.[DeliveryVarianceDays]    = r.[DeliveryVarianceDays],
                    f.[IsOnTime]                = r.[IsOnTime],
                    f.[RowHash]                 = r.[RowHash],
                    f.[BatchID]                 = @BatchID,
                    f.[ModifiedAtUtc]           = @NowUtc
                FROM [dw].[FactPurchaseReceipt] AS f
                INNER JOIN #ResolvedPR AS r
                    ON r.[SourceSystemCode] = f.[SourceSystemCode]
                   AND r.[SourceReceiptLineID] = f.[SourceReceiptLineID]
                WHERE f.[RowHash] <> r.[RowHash]
                   OR f.[SupplierKey] <> r.[SupplierKey]
                   OR f.[ProductKey] <> r.[ProductKey]
                   OR f.[DistributionCentreKey] <> r.[DistributionCentreKey];
                SET @Updated = @@ROWCOUNT;

                INSERT INTO [dw].[FactPurchaseReceipt]
                (
                    [ReceiptDateKey], [OrderDateKey], [ExpectedDeliveryDateKey], [ExpiryDateKey],
                    [SupplierKey], [ProductKey], [DistributionCentreKey],
                    [SourceSystemCode], [PurchaseReceiptID], [PurchaseReceiptLineID],
                    [PurchaseOrderID], [PurchaseOrderLineID], [ReceiptNumber], [PurchaseOrderNumber],
                    [SourceReceiptLineID], [LineNumber], [LotNumber], [ReceiptStatus],
                    [SupplierDeliveryNote], [RejectionReason],
                    [IsReceiptDeleted], [IsLineDeleted], [IsOrderDeleted],
                    [ReceivedQuantity], [AcceptedQuantity], [RejectedQuantity],
                    [DeliveryVarianceDays], [IsOnTime], [RowHash], [BatchID], [CreatedAtUtc], [ModifiedAtUtc]
                )
                SELECT
                    r.[ReceiptDateKey], r.[OrderDateKey], r.[ExpectedDeliveryDateKey], r.[ExpiryDateKey],
                    r.[SupplierKey], r.[ProductKey], r.[DistributionCentreKey],
                    r.[SourceSystemCode], r.[PurchaseReceiptID], r.[PurchaseReceiptLineID],
                    r.[PurchaseOrderID], r.[PurchaseOrderLineID], r.[ReceiptNumber], r.[PurchaseOrderNumber],
                    r.[SourceReceiptLineID], r.[LineNumber], r.[LotNumber], r.[ReceiptStatus],
                    r.[SupplierDeliveryNote], r.[RejectionReason],
                    r.[IsReceiptDeleted], r.[IsLineDeleted], r.[IsOrderDeleted],
                    r.[ReceivedQuantity], r.[AcceptedQuantity], r.[RejectedQuantity],
                    r.[DeliveryVarianceDays], r.[IsOnTime], r.[RowHash], @BatchID, @NowUtc, @NowUtc
                FROM #ResolvedPR AS r
                WHERE NOT EXISTS (
                    SELECT 1 FROM [dw].[FactPurchaseReceipt] AS f
                    WHERE f.[SourceSystemCode] = r.[SourceSystemCode]
                      AND f.[SourceReceiptLineID] = r.[SourceReceiptLineID]
                );
                SET @Inserted = @@ROWCOUNT;

                DROP TABLE #ResolvedPR;
                SELECT @Inserted, @Updated;
                """,
                batch.batch_id,
            )
            ins, upd = cur.fetchone()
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

        return FactLoadMetrics(
            fact_name="FactPurchaseReceipt",
            rows_inserted=int(ins),
            rows_updated=int(upd),
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def load_fact_sales(
        self, dw_conn: pyodbc.Connection, *, batch: BatchRunRecord, commit: bool = True
    ) -> FactLoadMetrics:
        t0 = time.perf_counter()
        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @BatchID BIGINT = ?;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @Updated INT = 0, @Inserted INT = 0;

                ;WITH OrderNet AS (
                    SELECT
                        [SalesOrderID],
                        SUM([NetLineTotal]) AS [OrderNetSum],
                        MAX([SalesOrderLineID]) AS [MaxLineID]
                    FROM [stg].[SalesOrderLine]
                    WHERE [BatchID] = @BatchID
                    GROUP BY [SalesOrderID]
                ),
                BaseTax AS (
                    SELECT
                        s.*,
                        CASE
                            WHEN onet.[OrderNetSum] IS NULL OR onet.[OrderNetSum] = 0 OR COALESCE(s.[HeaderTaxTotalAmount], 0) = 0
                                THEN CAST(0.0000 AS DECIMAL(19,4))
                            ELSE CAST(ROUND(s.[HeaderTaxTotalAmount] * s.[NetLineTotal] / onet.[OrderNetSum], 4) AS DECIMAL(19,4))
                        END AS [RawTax],
                        onet.[MaxLineID]
                    FROM [stg].[SalesOrderLine] AS s
                    INNER JOIN OrderNet AS onet ON onet.[SalesOrderID] = s.[SalesOrderID]
                    WHERE s.[BatchID] = @BatchID
                ),
                TaxResidual AS (
                    SELECT
                        [SalesOrderID],
                        COALESCE(MAX([HeaderTaxTotalAmount]), 0) - SUM([RawTax]) AS [Residual]
                    FROM BaseTax
                    GROUP BY [SalesOrderID]
                ),
                Resolved AS (
                    SELECT
                        CONVERT(INT, CONVERT(CHAR(8), bt.[OrderDate], 112))            AS [OrderDateKey],
                        COALESCE(CONVERT(INT, CONVERT(CHAR(8), bt.[RequiredDeliveryDate], 112)), 99991231) AS [RequiredDeliveryDateKey],
                        COALESCE(cust.[CustomerKey], -1)                               AS [CustomerKey],
                        COALESCE(prod.[ProductKey], -1)                                AS [ProductKey],
                        COALESCE(dc.[DistributionCentreKey], -1)                       AS [DistributionCentreKey],
                        bt.[SourceSystemCode],
                        bt.[SalesOrderID],
                        bt.[SalesOrderLineID],
                        bt.[OrderNumber],
                        bt.[SourceOrderID],
                        bt.[SourceOrderLineID],
                        bt.[LineNumber],
                        bt.[OrderStatus],
                        bt.[CurrencyCode],
                        bt.[IsOrderDeleted],
                        bt.[IsLineDeleted],
                        bt.[OrderedQuantity],
                        bt.[UnitPrice],
                        bt.[DiscountRate],
                        bt.[DiscountAmount],
                        bt.[GrossLineAmount],
                        bt.[NetLineTotal],
                        CASE WHEN bt.[SalesOrderLineID] = bt.[MaxLineID]
                             THEN bt.[RawTax] + tr.[Residual]
                             ELSE bt.[RawTax] END                                      AS [AllocatedTaxAmount],
                        bt.[NetLineTotal] + CASE WHEN bt.[SalesOrderLineID] = bt.[MaxLineID]
                             THEN bt.[RawTax] + tr.[Residual]
                             ELSE bt.[RawTax] END                                      AS [LineTotalWithTax],
                        bt.[RowHash]
                    FROM BaseTax AS bt
                    INNER JOIN TaxResidual AS tr ON tr.[SalesOrderID] = bt.[SalesOrderID]
                    LEFT JOIN [dw].[DimDistributionCentre] AS dc
                        ON dc.[CentreCode] = bt.[OrderCentreCode] AND dc.[DistributionCentreKey] > 0
                    OUTER APPLY (
                        SELECT TOP 1 c.[CustomerKey]
                        FROM [dw].[DimCustomer] AS c
                        WHERE c.[CustomerCode] = bt.[CustomerCode]
                          AND c.[CustomerKey] > 0
                          AND c.[EffectiveFromUtc] <= CAST(bt.[OrderDate] AS DATETIME2(3))
                          AND CAST(bt.[OrderDate] AS DATETIME2(3)) < c.[EffectiveToUtc]
                        ORDER BY c.[EffectiveFromUtc] DESC
                    ) AS cust
                    OUTER APPLY (
                        SELECT TOP 1 p.[ProductKey]
                        FROM [dw].[DimProduct] AS p
                        WHERE p.[ProductCode] = bt.[ProductCode]
                          AND p.[ProductKey] > 0
                          AND p.[EffectiveFromUtc] <= CAST(bt.[OrderDate] AS DATETIME2(3))
                          AND CAST(bt.[OrderDate] AS DATETIME2(3)) < p.[EffectiveToUtc]
                        ORDER BY p.[EffectiveFromUtc] DESC
                    ) AS prod
                )
                SELECT * INTO #ResolvedSales FROM Resolved;

                UPDATE f
                SET
                    f.[OrderDateKey]            = r.[OrderDateKey],
                    f.[RequiredDeliveryDateKey] = r.[RequiredDeliveryDateKey],
                    f.[CustomerKey]             = r.[CustomerKey],
                    f.[ProductKey]              = r.[ProductKey],
                    f.[DistributionCentreKey]   = r.[DistributionCentreKey],
                    f.[OrderStatus]             = r.[OrderStatus],
                    f.[CurrencyCode]            = r.[CurrencyCode],
                    f.[IsOrderDeleted]          = r.[IsOrderDeleted],
                    f.[IsLineDeleted]           = r.[IsLineDeleted],
                    f.[OrderedQuantity]         = r.[OrderedQuantity],
                    f.[UnitPrice]               = r.[UnitPrice],
                    f.[DiscountRate]            = r.[DiscountRate],
                    f.[DiscountAmount]          = r.[DiscountAmount],
                    f.[GrossLineAmount]         = r.[GrossLineAmount],
                    f.[NetLineTotal]            = r.[NetLineTotal],
                    f.[AllocatedTaxAmount]      = r.[AllocatedTaxAmount],
                    f.[LineTotalWithTax]        = r.[LineTotalWithTax],
                    f.[RowHash]                 = r.[RowHash],
                    f.[BatchID]                 = @BatchID,
                    f.[ModifiedAtUtc]           = @NowUtc
                FROM [dw].[FactSales] AS f
                INNER JOIN #ResolvedSales AS r
                    ON r.[SourceSystemCode] = f.[SourceSystemCode]
                   AND r.[SourceOrderLineID] = f.[SourceOrderLineID]
                WHERE f.[RowHash] <> r.[RowHash]
                   OR f.[AllocatedTaxAmount] <> r.[AllocatedTaxAmount]
                   OR f.[LineTotalWithTax] <> r.[LineTotalWithTax]
                   OR f.[CustomerKey] <> r.[CustomerKey]
                   OR f.[ProductKey] <> r.[ProductKey]
                   OR f.[DistributionCentreKey] <> r.[DistributionCentreKey];
                SET @Updated = @@ROWCOUNT;

                INSERT INTO [dw].[FactSales]
                (
                    [OrderDateKey], [RequiredDeliveryDateKey], [CustomerKey], [ProductKey], [DistributionCentreKey],
                    [SourceSystemCode], [SalesOrderID], [SalesOrderLineID], [OrderNumber],
                    [SourceOrderID], [SourceOrderLineID], [LineNumber],
                    [OrderStatus], [CurrencyCode], [IsOrderDeleted], [IsLineDeleted],
                    [OrderedQuantity], [UnitPrice], [DiscountRate], [DiscountAmount],
                    [GrossLineAmount], [NetLineTotal], [AllocatedTaxAmount], [LineTotalWithTax],
                    [RowHash], [BatchID], [CreatedAtUtc], [ModifiedAtUtc]
                )
                SELECT
                    r.[OrderDateKey], r.[RequiredDeliveryDateKey], r.[CustomerKey], r.[ProductKey], r.[DistributionCentreKey],
                    r.[SourceSystemCode], r.[SalesOrderID], r.[SalesOrderLineID], r.[OrderNumber],
                    r.[SourceOrderID], r.[SourceOrderLineID], r.[LineNumber],
                    r.[OrderStatus], r.[CurrencyCode], r.[IsOrderDeleted], r.[IsLineDeleted],
                    r.[OrderedQuantity], r.[UnitPrice], r.[DiscountRate], r.[DiscountAmount],
                    r.[GrossLineAmount], r.[NetLineTotal], r.[AllocatedTaxAmount], r.[LineTotalWithTax],
                    r.[RowHash], @BatchID, @NowUtc, @NowUtc
                FROM #ResolvedSales AS r
                WHERE NOT EXISTS (
                    SELECT 1 FROM [dw].[FactSales] AS f
                    WHERE f.[SourceSystemCode] = r.[SourceSystemCode]
                      AND f.[SourceOrderLineID] = r.[SourceOrderLineID]
                );
                SET @Inserted = @@ROWCOUNT;

                DROP TABLE #ResolvedSales;
                SELECT @Inserted, @Updated;
                """,
                batch.batch_id,
            )
            ins, upd = cur.fetchone()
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

        return FactLoadMetrics(
            fact_name="FactSales",
            rows_inserted=int(ins),
            rows_updated=int(upd),
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def _quarantine_invalid_failed_returned_lines(
        self,
        dw_conn: pyodbc.Connection,
        ctl_conn: pyodbc.Connection,
        *,
        batch_id: int,
    ) -> int:
        """Quarantine Failed/Returned staging lines with DeliveredAtUtc IS NULL and DeliveredQuantity <> 0."""
        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SELECT [StagingID], [SourceDeliveryLineID], [DeliveryNumber], [DeliveryStatus],
                       [DispatchedQuantity], [DeliveredQuantity], [ReturnedQuantity]
                FROM [stg].[DeliveryLine]
                WHERE [BatchID] = ?
                  AND [DeliveryStatus] IN ('Failed', 'Returned')
                  AND [DeliveredAtUtc] IS NULL
                  AND [DeliveredQuantity] <> 0;
                """,
                batch_id,
            )
            bad_rows = cur.fetchall()
            drain_cursor(cur)
        finally:
            try:
                cur.close()
            except Exception:
                pass

        for r in bad_rows:
            payload = json.dumps(
                {
                    "StagingID": int(r[0]),
                    "SourceDeliveryLineID": str(r[1]),
                    "DeliveryNumber": str(r[2]),
                    "DeliveryStatus": str(r[3]),
                    "DispatchedQuantity": str(r[4]),
                    "DeliveredQuantity": str(r[5]),
                    "ReturnedQuantity": str(r[6]),
                }
            )
            self.control_repo.record_quarantine(
                ctl_conn,
                QuarantineRecord(
                    batch_id=batch_id,
                    source_table="logistics.DeliveryLine",
                    business_key=str(r[1]),
                    issue_type="DqViolation",
                    severity="Error",
                    reason=(
                        f"{r[3]} delivery line with DeliveredAtUtc IS NULL has "
                        f"non-zero DeliveredQuantity={r[5]}."
                    ),
                    payload_format="Json",
                    payload_json=payload,
                ),
            )
        return len(bad_rows)

    def load_fact_delivery(
        self,
        dw_conn: pyodbc.Connection,
        ctl_conn: pyodbc.Connection,
        *,
        batch: BatchRunRecord,
        commit: bool = True,
    ) -> FactLoadMetrics:
        """Load dw.FactDelivery enforcing the 5-rule KPI precedence, Sri Lanka TZ, and nullable ShortQuantity."""
        t0 = time.perf_counter()
        quarantined = self._quarantine_invalid_failed_returned_lines(
            dw_conn, ctl_conn, batch_id=batch.batch_id
        )

        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @BatchID BIGINT = ?;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @Updated INT = 0, @Inserted INT = 0;

                ;WITH Filtered AS (
                    SELECT s.*
                    FROM [stg].[DeliveryLine] AS s
                    WHERE s.[BatchID] = @BatchID
                      AND NOT (
                          s.[DeliveryStatus] IN ('Failed', 'Returned')
                          AND s.[DeliveredAtUtc] IS NULL
                          AND s.[DeliveredQuantity] <> 0
                      )
                ),
                Evaluated AS (
                    SELECT
                        CONVERT(INT, CONVERT(CHAR(8), f.[PlannedDeliveryDate], 112)) AS [PlannedDeliveryDateKey],
                        COALESCE(CONVERT(INT, CONVERT(CHAR(8), CAST(f.[DispatchedAtUtc] AS DATE), 112)), 99991231) AS [DispatchedDateKey],
                        COALESCE(
                            CONVERT(INT, CONVERT(CHAR(8),
                                CAST((f.[DeliveredAtUtc] AT TIME ZONE 'UTC') AT TIME ZONE 'Sri Lanka Standard Time' AS DATE), 112)),
                            99991231
                        ) AS [DeliveredDateKey],
                        CONVERT(INT, CONVERT(CHAR(8), f.[OrderDate], 112)) AS [OrderDateKey],
                        COALESCE(cust.[CustomerKey], -1) AS [CustomerKey],
                        COALESCE(prod.[ProductKey], -1)  AS [ProductKey],
                        COALESCE(dc.[DistributionCentreKey], -1) AS [DistributionCentreKey],
                        CASE WHEN f.[CarrierCode] IS NULL THEN -2 ELSE COALESCE(ca.[CarrierKey], -1) END AS [CarrierKey],
                        f.[SourceSystemCode],
                        f.[DeliveryID],
                        f.[DeliveryLineID],
                        f.[DeliveryNumber],
                        f.[SalesOrderID],
                        f.[SalesOrderLineID],
                        f.[OrderNumber],
                        f.[SourceDeliveryLineID],
                        f.[LineNumber],
                        f.[RouteCode],
                        f.[StopSequence],
                        f.[VehicleCode],
                        f.[LotNumber],
                        f.[DeliveryStatus],
                        f.[ProofOfDeliveryRef],
                        f.[ReceivedByName],
                        f.[FailureReason],
                        f.[LineExceptionReason],
                        f.[DispatchedAtUtc],
                        f.[DeliveredAtUtc],
                        f.[IsDeliveryDeleted],
                        f.[IsLineDeleted],
                        f.[PlannedQuantity],
                        f.[DispatchedQuantity],
                        f.[DeliveredQuantity],
                        f.[ReturnedQuantity],
                        /* ShortQuantity semantics (nullable for non-final, 0 for Cancelled, formula for final) */
                        CASE
                            WHEN f.[DeliveryStatus] IN ('Planned', 'Picking', 'Dispatched', 'InTransit') THEN NULL
                            WHEN f.[DeliveryStatus] = 'Cancelled' THEN CAST(0.000 AS DECIMAL(18,3))
                            ELSE f.[DispatchedQuantity] - f.[DeliveredQuantity] - f.[ReturnedQuantity]
                        END AS [ShortQuantity],
                        CASE
                            WHEN f.[DispatchedAtUtc] IS NOT NULL AND f.[DeliveredAtUtc] IS NOT NULL
                            THEN CAST(DATEDIFF(MINUTE, f.[DispatchedAtUtc], f.[DeliveredAtUtc]) AS DECIMAL(10,2)) / 60.0
                            ELSE NULL
                        END AS [DispatchToDeliveryHours],
                        /* 5-Rule Ordered KPI Precedence */
                        CASE
                            WHEN f.[IsDeliveryDeleted] = 1 OR f.[IsLineDeleted] = 1 OR f.[DeliveryStatus] = 'Cancelled' THEN NULL
                            WHEN f.[DeliveryStatus] IN ('Failed', 'Returned') AND f.[DeliveredAtUtc] IS NULL THEN NULL
                            WHEN f.[DeliveryStatus] = 'PartiallyDelivered' AND f.[DeliveredAtUtc] IS NULL THEN NULL
                            WHEN f.[DeliveryStatus] IN ('Planned', 'Picking', 'Dispatched', 'InTransit') AND f.[DeliveredAtUtc] IS NULL THEN NULL
                            WHEN f.[DeliveryStatus] = 'Delivered' AND f.[DeliveredAtUtc] IS NOT NULL THEN
                                CASE WHEN CAST((f.[DeliveredAtUtc] AT TIME ZONE 'UTC') AT TIME ZONE 'Sri Lanka Standard Time' AS DATE) <= f.[PlannedDeliveryDate]
                                     THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END
                            ELSE NULL
                        END AS [IsDeliveredOnTime],
                        CASE
                            WHEN f.[IsDeliveryDeleted] = 1 OR f.[IsLineDeleted] = 1 OR f.[DeliveryStatus] = 'Cancelled' THEN NULL
                            WHEN f.[DeliveryStatus] IN ('Failed', 'Returned') AND f.[DeliveredAtUtc] IS NULL THEN CAST(0 AS BIT)
                            WHEN f.[DeliveryStatus] = 'PartiallyDelivered' AND f.[DeliveredAtUtc] IS NULL THEN
                                CASE WHEN f.[DispatchedQuantity] > 0 AND f.[DeliveredQuantity] = f.[DispatchedQuantity] AND f.[ReturnedQuantity] = 0
                                     THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END
                            WHEN f.[DeliveryStatus] IN ('Planned', 'Picking', 'Dispatched', 'InTransit') AND f.[DeliveredAtUtc] IS NULL THEN NULL
                            WHEN f.[DeliveryStatus] = 'Delivered' AND f.[DeliveredAtUtc] IS NOT NULL THEN
                                CASE WHEN f.[DispatchedQuantity] > 0 AND f.[DeliveredQuantity] = f.[DispatchedQuantity] AND f.[ReturnedQuantity] = 0
                                     THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END
                            ELSE NULL
                        END AS [IsInFull],
                        CASE
                            WHEN f.[IsDeliveryDeleted] = 1 OR f.[IsLineDeleted] = 1 OR f.[DeliveryStatus] = 'Cancelled' THEN NULL
                            WHEN f.[DeliveryStatus] IN ('Failed', 'Returned') AND f.[DeliveredAtUtc] IS NULL THEN CAST(0 AS BIT)
                            WHEN f.[DeliveryStatus] = 'PartiallyDelivered' AND f.[DeliveredAtUtc] IS NULL THEN
                                CASE WHEN f.[DispatchedQuantity] > 0 AND f.[DeliveredQuantity] = f.[DispatchedQuantity] AND f.[ReturnedQuantity] = 0
                                     THEN NULL ELSE CAST(0 AS BIT) END
                            WHEN f.[DeliveryStatus] IN ('Planned', 'Picking', 'Dispatched', 'InTransit') AND f.[DeliveredAtUtc] IS NULL THEN NULL
                            WHEN f.[DeliveryStatus] = 'Delivered' AND f.[DeliveredAtUtc] IS NOT NULL THEN
                                CASE WHEN CAST((f.[DeliveredAtUtc] AT TIME ZONE 'UTC') AT TIME ZONE 'Sri Lanka Standard Time' AS DATE) <= f.[PlannedDeliveryDate]
                                      AND f.[DispatchedQuantity] > 0 AND f.[DeliveredQuantity] = f.[DispatchedQuantity] AND f.[ReturnedQuantity] = 0
                                     THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END
                            ELSE NULL
                        END AS [IsOTIF],
                        f.[RowHash]
                    FROM Filtered AS f
                    LEFT JOIN [dw].[DimDistributionCentre] AS dc
                        ON dc.[CentreCode] = f.[FulfillingCentreCode] AND dc.[DistributionCentreKey] > 0
                    LEFT JOIN [dw].[DimCarrier] AS ca
                        ON ca.[CarrierCode] = f.[CarrierCode] AND ca.[CarrierKey] > 0
                    OUTER APPLY (
                        SELECT TOP 1 c.[CustomerKey]
                        FROM [dw].[DimCustomer] AS c
                        WHERE c.[CustomerCode] = f.[CustomerCode]
                          AND c.[CustomerKey] > 0
                          AND c.[EffectiveFromUtc] <= COALESCE(f.[DispatchedAtUtc], CAST(f.[PlannedDeliveryDate] AS DATETIME2(3)))
                          AND COALESCE(f.[DispatchedAtUtc], CAST(f.[PlannedDeliveryDate] AS DATETIME2(3))) < c.[EffectiveToUtc]
                        ORDER BY c.[EffectiveFromUtc] DESC
                    ) AS cust
                    OUTER APPLY (
                        SELECT TOP 1 p.[ProductKey]
                        FROM [dw].[DimProduct] AS p
                        WHERE p.[ProductCode] = f.[ProductCode]
                          AND p.[ProductKey] > 0
                          AND p.[EffectiveFromUtc] <= COALESCE(f.[DispatchedAtUtc], CAST(f.[PlannedDeliveryDate] AS DATETIME2(3)))
                          AND COALESCE(f.[DispatchedAtUtc], CAST(f.[PlannedDeliveryDate] AS DATETIME2(3))) < p.[EffectiveToUtc]
                        ORDER BY p.[EffectiveFromUtc] DESC
                    ) AS prod
                )
                SELECT * INTO #ResolvedDelivery FROM Evaluated;

                UPDATE f
                SET
                    f.[PlannedDeliveryDateKey]  = r.[PlannedDeliveryDateKey],
                    f.[DispatchedDateKey]       = r.[DispatchedDateKey],
                    f.[DeliveredDateKey]        = r.[DeliveredDateKey],
                    f.[OrderDateKey]            = r.[OrderDateKey],
                    f.[CustomerKey]             = r.[CustomerKey],
                    f.[ProductKey]              = r.[ProductKey],
                    f.[DistributionCentreKey]   = r.[DistributionCentreKey],
                    f.[CarrierKey]              = r.[CarrierKey],
                    f.[RouteCode]               = r.[RouteCode],
                    f.[StopSequence]            = r.[StopSequence],
                    f.[VehicleCode]             = r.[VehicleCode],
                    f.[LotNumber]               = r.[LotNumber],
                    f.[DeliveryStatus]          = r.[DeliveryStatus],
                    f.[ProofOfDeliveryRef]      = r.[ProofOfDeliveryRef],
                    f.[ReceivedByName]          = r.[ReceivedByName],
                    f.[FailureReason]           = r.[FailureReason],
                    f.[LineExceptionReason]     = r.[LineExceptionReason],
                    f.[DispatchedAtUtc]         = r.[DispatchedAtUtc],
                    f.[DeliveredAtUtc]          = r.[DeliveredAtUtc],
                    f.[IsDeliveryDeleted]       = r.[IsDeliveryDeleted],
                    f.[IsLineDeleted]           = r.[IsLineDeleted],
                    f.[PlannedQuantity]         = r.[PlannedQuantity],
                    f.[DispatchedQuantity]      = r.[DispatchedQuantity],
                    f.[DeliveredQuantity]       = r.[DeliveredQuantity],
                    f.[ReturnedQuantity]        = r.[ReturnedQuantity],
                    f.[ShortQuantity]           = r.[ShortQuantity],
                    f.[DispatchToDeliveryHours] = r.[DispatchToDeliveryHours],
                    f.[IsDeliveredOnTime]       = r.[IsDeliveredOnTime],
                    f.[IsInFull]                = r.[IsInFull],
                    f.[IsOTIF]                  = r.[IsOTIF],
                    f.[RowHash]                 = r.[RowHash],
                    f.[BatchID]                 = @BatchID,
                    f.[ModifiedAtUtc]           = @NowUtc
                FROM [dw].[FactDelivery] AS f
                INNER JOIN #ResolvedDelivery AS r
                    ON r.[SourceSystemCode] = f.[SourceSystemCode]
                   AND r.[SourceDeliveryLineID] = f.[SourceDeliveryLineID]
                WHERE f.[RowHash] <> r.[RowHash]
                   OR f.[CustomerKey] <> r.[CustomerKey]
                   OR f.[ProductKey] <> r.[ProductKey]
                   OR f.[DistributionCentreKey] <> r.[DistributionCentreKey]
                   OR f.[CarrierKey] <> r.[CarrierKey];
                SET @Updated = @@ROWCOUNT;

                INSERT INTO [dw].[FactDelivery]
                (
                    [PlannedDeliveryDateKey], [DispatchedDateKey], [DeliveredDateKey], [OrderDateKey],
                    [CustomerKey], [ProductKey], [DistributionCentreKey], [CarrierKey],
                    [SourceSystemCode], [DeliveryID], [DeliveryLineID], [DeliveryNumber],
                    [SalesOrderID], [SalesOrderLineID], [OrderNumber], [SourceDeliveryLineID], [LineNumber],
                    [RouteCode], [StopSequence], [VehicleCode], [LotNumber],
                    [DeliveryStatus], [ProofOfDeliveryRef], [ReceivedByName], [FailureReason], [LineExceptionReason],
                    [DispatchedAtUtc], [DeliveredAtUtc], [IsDeliveryDeleted], [IsLineDeleted],
                    [PlannedQuantity], [DispatchedQuantity], [DeliveredQuantity], [ReturnedQuantity],
                    [ShortQuantity], [DispatchToDeliveryHours],
                    [IsDeliveredOnTime], [IsInFull], [IsOTIF],
                    [RowHash], [BatchID], [CreatedAtUtc], [ModifiedAtUtc]
                )
                SELECT
                    r.[PlannedDeliveryDateKey], r.[DispatchedDateKey], r.[DeliveredDateKey], r.[OrderDateKey],
                    r.[CustomerKey], r.[ProductKey], r.[DistributionCentreKey], r.[CarrierKey],
                    r.[SourceSystemCode], r.[DeliveryID], r.[DeliveryLineID], r.[DeliveryNumber],
                    r.[SalesOrderID], r.[SalesOrderLineID], r.[OrderNumber], r.[SourceDeliveryLineID], r.[LineNumber],
                    r.[RouteCode], r.[StopSequence], r.[VehicleCode], r.[LotNumber],
                    r.[DeliveryStatus], r.[ProofOfDeliveryRef], r.[ReceivedByName], r.[FailureReason], r.[LineExceptionReason],
                    r.[DispatchedAtUtc], r.[DeliveredAtUtc], r.[IsDeliveryDeleted], r.[IsLineDeleted],
                    r.[PlannedQuantity], r.[DispatchedQuantity], r.[DeliveredQuantity], r.[ReturnedQuantity],
                    r.[ShortQuantity], r.[DispatchToDeliveryHours],
                    r.[IsDeliveredOnTime], r.[IsInFull], r.[IsOTIF],
                    r.[RowHash], @BatchID, @NowUtc, @NowUtc
                FROM #ResolvedDelivery AS r
                WHERE NOT EXISTS (
                    SELECT 1 FROM [dw].[FactDelivery] AS f
                    WHERE f.[SourceSystemCode] = r.[SourceSystemCode]
                      AND f.[SourceDeliveryLineID] = r.[SourceDeliveryLineID]
                );
                SET @Inserted = @@ROWCOUNT;

                DROP TABLE #ResolvedDelivery;
                SELECT @Inserted, @Updated;
                """,
                batch.batch_id,
            )
            ins, upd = cur.fetchone()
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

        return FactLoadMetrics(
            fact_name="FactDelivery",
            rows_inserted=int(ins),
            rows_updated=int(upd),
            rows_quarantined=quarantined,
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def load_fact_inventory_transaction(
        self, dw_conn: pyodbc.Connection, *, batch: BatchRunRecord, commit: bool = True
    ) -> FactLoadMetrics:
        """Append-only loader for dw.FactInventoryTransaction (idempotent by InventoryTransactionID)."""
        t0 = time.perf_counter()
        cur = dw_conn.cursor()
        try:
            cur.execute(
                """
                SET NOCOUNT ON;
                DECLARE @BatchID BIGINT = ?;
                DECLARE @NowUtc DATETIME2(3) = SYSUTCDATETIME();
                DECLARE @Inserted INT = 0;

                INSERT INTO [dw].[FactInventoryTransaction]
                (
                    [OccurredDateKey], [PostedDateKey], [ExpiryDateKey],
                    [ProductKey], [DistributionCentreKey],
                    [InventoryTransactionID], [InventoryLotID], [PostingReference],
                    [LotNumber], [IsSystemGeneratedLot], [MovementType],
                    [SourceDocumentType], [SourceDocumentID], [SourceDocumentLineID],
                    [OccurredAtUtc], [PostedAtUtc], [CreatedBy], [Notes],
                    [QuantityChange], [AbsoluteQuantity], [InboundQuantity], [OutboundQuantity],
                    [BatchID], [CreatedAtUtc]
                )
                SELECT
                    CONVERT(INT, CONVERT(CHAR(8), CAST(s.[OccurredAtUtc] AS DATE), 112)),
                    CONVERT(INT, CONVERT(CHAR(8), CAST(s.[PostedAtUtc] AS DATE), 112)),
                    COALESCE(CONVERT(INT, CONVERT(CHAR(8), s.[ExpiryDate], 112)), 99991231),
                    COALESCE(prod.[ProductKey], -1),
                    COALESCE(dc.[DistributionCentreKey], -1),
                    s.[InventoryTransactionID],
                    s.[InventoryLotID],
                    s.[PostingReference],
                    s.[LotNumber],
                    s.[IsSystemGeneratedLot],
                    s.[MovementType],
                    s.[SourceDocumentType],
                    s.[SourceDocumentID],
                    s.[SourceDocumentLineID],
                    s.[OccurredAtUtc],
                    s.[PostedAtUtc],
                    s.[CreatedBy],
                    s.[Notes],
                    s.[QuantityChange],
                    ABS(s.[QuantityChange]),
                    CASE WHEN s.[QuantityChange] > 0 THEN s.[QuantityChange] ELSE CAST(0.000 AS DECIMAL(18,3)) END,
                    CASE WHEN s.[QuantityChange] < 0 THEN ABS(s.[QuantityChange]) ELSE CAST(0.000 AS DECIMAL(18,3)) END,
                    @BatchID,
                    @NowUtc
                FROM [stg].[InventoryTransaction] AS s
                LEFT JOIN [dw].[DimDistributionCentre] AS dc
                    ON dc.[CentreCode] = s.[CentreCode] AND dc.[DistributionCentreKey] > 0
                OUTER APPLY (
                    SELECT TOP 1 p.[ProductKey]
                    FROM [dw].[DimProduct] AS p
                    WHERE p.[ProductCode] = s.[ProductCode]
                      AND p.[ProductKey] > 0
                      AND p.[EffectiveFromUtc] <= s.[OccurredAtUtc]
                      AND s.[OccurredAtUtc] < p.[EffectiveToUtc]
                    ORDER BY p.[EffectiveFromUtc] DESC
                ) AS prod
                WHERE s.[BatchID] = @BatchID
                  AND NOT EXISTS (
                      SELECT 1 FROM [dw].[FactInventoryTransaction] AS f
                      WHERE f.[InventoryTransactionID] = s.[InventoryTransactionID]
                  );
                SET @Inserted = @@ROWCOUNT;

                SELECT @Inserted;
                """,
                batch.batch_id,
            )
            ins = int(cur.fetchone()[0])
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

        return FactLoadMetrics(
            fact_name="FactInventoryTransaction",
            rows_inserted=ins,
            rows_updated=0,
            duration_ms=int((time.perf_counter() - t0) * 1000),
        )

    def load_all_facts(
        self,
        *,
        batch: BatchRunRecord,
        dw_conn: pyodbc.Connection | None = None,
        ctl_conn: pyodbc.Connection | None = None,
        commit: bool = True,
    ) -> FactLoadSummary:
        """Load all 5 fact tables in dependency order.

        When dw_conn is provided with commit=False, participates in the caller's single
        atomic DW publication transaction with zero inner commits while writing quarantine
        diagnostics on ctl_conn outside the DW transaction.
        """
        def _run_on_conns(d_conn: pyodbc.Connection, c_conn: pyodbc.Connection) -> list[FactLoadMetrics]:
            return [
                self.load_fact_purchase(d_conn, batch=batch, commit=commit),
                self.load_fact_purchase_receipt(d_conn, batch=batch, commit=commit),
                self.load_fact_sales(d_conn, batch=batch, commit=commit),
                self.load_fact_delivery(d_conn, c_conn, batch=batch, commit=commit),
                self.load_fact_inventory_transaction(d_conn, batch=batch, commit=commit),
            ]

        if dw_conn is not None and ctl_conn is not None:
            metrics = _run_on_conns(dw_conn, ctl_conn)
        elif dw_conn is not None:
            with self.db_manager.connect("control", allow_write=True, autocommit=True) as owned_ctl:
                metrics = _run_on_conns(dw_conn, owned_ctl)
        else:
            with self.db_manager.connect("dw", allow_write=True, autocommit=False) as owned_dw:
                with self.db_manager.connect("control", allow_write=True, autocommit=True) as owned_ctl:
                    metrics = _run_on_conns(owned_dw, owned_ctl)

        summary = FactLoadSummary(
            batch_id=batch.batch_id,
            facts=metrics,
            total_inserted=sum(m.rows_inserted for m in metrics),
            total_updated=sum(m.rows_updated for m in metrics),
            total_quarantined=sum(m.rows_quarantined for m in metrics),
        )
        self.logger.info(
            "Completed all Phase 8B.5 fact loads.",
            step="FACTS",
            batch_id=batch.batch_id,
            total_inserted=summary.total_inserted,
            total_updated=summary.total_updated,
            total_quarantined=summary.total_quarantined,
        )
        return summary
