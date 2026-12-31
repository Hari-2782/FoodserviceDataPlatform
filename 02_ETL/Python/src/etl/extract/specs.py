"""Declarative registry mapping all 14 ctl.Watermark sources to all 10 stg.* staging tables."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Literal

HashMode = Literal["single", "split_customer", "none"]


@dataclass(frozen=True)
class StagingTargetSpec:
    """Defines how a source entity (or header+line pair) is extracted and landed into stg.*."""

    name: str
    staging_table: str
    # (SourceSchema, SourceTable) pairs matching ctl.Watermark
    primary_watermark_key: tuple[str, str]
    header_watermark_key: tuple[str, str] | None
    strategy: Literal["FULL_HASH", "COMPOSITE_TS_PK", "MONOTONIC_PK"]
    hash_mode: HashMode
    # SELECT query with {WHERE_CLAUSE} placeholder; returns business columns followed by
    # trailing watermark tracking columns when strategy != FULL_HASH
    select_sql_template: str
    # Exact staging columns AFTER (BatchID, SourceDatabase) and BEFORE trailing hash col(s)
    staging_data_columns: tuple[str, ...]
    # Indexes into the SELECT row used to compute RowHash (or RowHashScd1 / RowHashScd2)
    hash_col_indices: tuple[int, ...] = ()
    hash_scd2_col_indices: tuple[int, ...] = ()
    # For COMPOSITE_TS_PK / MONOTONIC_PK: column expressions used in WHERE predicate
    line_ts_expr: str | None = None
    line_pk_expr: str | None = None
    header_ts_expr: str | None = None
    header_pk_expr: str | None = None
    # Trailing metadata column count appended to SELECT for watermark tracking (not inserted into stg.*)
    trailing_wm_cols: int = 0

    @property
    def insert_columns(self) -> tuple[str, ...]:
        base = ("BatchID", "SourceDatabase") + self.staging_data_columns
        if self.hash_mode == "single":
            return base + ("RowHash",)
        if self.hash_mode == "split_customer":
            return base + ("RowHashScd1", "RowHashScd2")
        return base

    def build_insert_sql(self) -> str:
        cols = ", ".join(f"[{c}]" for c in self.insert_columns)
        placeholders = ", ".join("?" for _ in self.insert_columns)
        return f"INSERT INTO {self.staging_table} ({cols}) VALUES ({placeholders});"


ALL_STAGING_TARGETS: tuple[StagingTargetSpec, ...] = (
    # ------------------------------------------------------------------
    # 1. core.DistributionCentre -> stg.DistributionCentre (FULL_HASH)
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="DistributionCentre",
        staging_table="[stg].[DistributionCentre]",
        primary_watermark_key=("core", "DistributionCentre"),
        header_watermark_key=None,
        strategy="FULL_HASH",
        hash_mode="single",
        select_sql_template="""
            SELECT
                dc.[DistributionCentreID],
                dc.[CentreCode],
                dc.[CentreName],
                dc.[City],
                dc.[Province],
                dc.[Country],
                dc.[IsActive],
                dc.[CreatedAt]
            FROM [core].[DistributionCentre] AS dc
            WHERE {WHERE_CLAUSE}
            ORDER BY dc.[DistributionCentreID] ASC;
        """,
        staging_data_columns=(
            "SourceCentreID",
            "CentreCode",
            "CentreName",
            "City",
            "Province",
            "Country",
            "IsActive",
            "SourceCreatedAt",
        ),
        # Business attributes: CentreName..IsActive (exclude SourceCentreID & SourceCreatedAt)
        hash_col_indices=(1, 2, 3, 4, 5, 6),
    ),
    # ------------------------------------------------------------------
    # 2. core.Supplier -> stg.Supplier (FULL_HASH)
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="Supplier",
        staging_table="[stg].[Supplier]",
        primary_watermark_key=("core", "Supplier"),
        header_watermark_key=None,
        strategy="FULL_HASH",
        hash_mode="single",
        select_sql_template="""
            SELECT
                s.[SupplierID],
                s.[SupplierCode],
                s.[SupplierName],
                s.[ContactEmail],
                s.[Phone],
                s.[Country],
                s.[IsActive],
                s.[CreatedAt]
            FROM [core].[Supplier] AS s
            WHERE {WHERE_CLAUSE}
            ORDER BY s.[SupplierID] ASC;
        """,
        staging_data_columns=(
            "SourceSupplierID",
            "SupplierCode",
            "SupplierName",
            "ContactEmail",
            "Phone",
            "Country",
            "IsActive",
            "SourceCreatedAt",
        ),
        hash_col_indices=(1, 2, 3, 4, 5, 6),
    ),
    # ------------------------------------------------------------------
    # 3. core.Product -> stg.Product (FULL_HASH, flattened category + supplier)
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="Product",
        staging_table="[stg].[Product]",
        primary_watermark_key=("core", "Product"),
        header_watermark_key=None,
        strategy="FULL_HASH",
        hash_mode="single",
        select_sql_template="""
            SELECT
                p.[ProductID],
                p.[ProductCode],
                p.[ProductName],
                pc.[CategoryCode],
                pc.[CategoryName],
                ppc.[CategoryCode] AS [ParentCategoryCode],
                ppc.[CategoryName] AS [ParentCategoryName],
                s.[SupplierCode]   AS [PrimarySupplierCode],
                s.[SupplierName]   AS [PrimarySupplierName],
                p.[UnitOfMeasure],
                CAST(p.[UnitCost] AS DECIMAL(19,4))  AS [UnitCost],
                CAST(p.[UnitPrice] AS DECIMAL(19,4)) AS [UnitPrice],
                p.[IsPerishable],
                p.[IsActive],
                p.[CreatedAt]
            FROM [core].[Product] AS p
            LEFT JOIN [core].[ProductCategory] AS pc
                ON pc.[ProductCategoryID] = p.[ProductCategoryID]
            LEFT JOIN [core].[ProductCategory] AS ppc
                ON ppc.[ProductCategoryID] = pc.[ParentCategoryID]
            LEFT JOIN [core].[Supplier] AS s
                ON s.[SupplierID] = p.[PrimarySupplierID]
            WHERE {WHERE_CLAUSE}
            ORDER BY p.[ProductID] ASC;
        """,
        staging_data_columns=(
            "SourceProductID",
            "ProductCode",
            "ProductName",
            "CategoryCode",
            "CategoryName",
            "ParentCategoryCode",
            "ParentCategoryName",
            "PrimarySupplierCode",
            "PrimarySupplierName",
            "UnitOfMeasure",
            "UnitCost",
            "UnitPrice",
            "IsPerishable",
            "IsActive",
            "SourceCreatedAt",
        ),
        # All SCD2 tracked attributes: ProductCode..IsActive
        hash_col_indices=(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13),
    ),
    # ------------------------------------------------------------------
    # 4. core.Customer -> stg.Customer (FULL_HASH, split SCD1 + SCD2 hashes)
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="Customer",
        staging_table="[stg].[Customer]",
        primary_watermark_key=("core", "Customer"),
        header_watermark_key=None,
        strategy="FULL_HASH",
        hash_mode="split_customer",
        select_sql_template="""
            SELECT
                c.[CustomerID],
                c.[CustomerCode],
                c.[CustomerName],
                c.[Email],
                c.[Phone],
                c.[CustomerType],
                c.[City],
                c.[Province],
                dc.[CentreCode] AS [HomeCentreCode],
                dc.[CentreName] AS [HomeCentreName],
                c.[IsActive],
                c.[CreatedAt]
            FROM [core].[Customer] AS c
            LEFT JOIN [core].[DistributionCentre] AS dc
                ON dc.[DistributionCentreID] = c.[DistributionCentreID]
            WHERE {WHERE_CLAUSE}
            ORDER BY c.[CustomerID] ASC;
        """,
        staging_data_columns=(
            "SourceCustomerID",
            "CustomerCode",
            "CustomerName",
            "Email",
            "Phone",
            "CustomerType",
            "City",
            "Province",
            "HomeCentreCode",
            "HomeCentreName",
            "IsActive",
            "SourceCreatedAt",
        ),
        # SCD1: CustomerName (2), Email (3), Phone (4)
        hash_col_indices=(2, 3, 4),
        # SCD2: CustomerType (5), City (6), Province (7), HomeCentreCode (8), HomeCentreName (9), IsActive (10)
        hash_scd2_col_indices=(5, 6, 7, 8, 9, 10),
    ),
    # ------------------------------------------------------------------
    # 5. logistics.Carrier -> stg.Carrier (FULL_HASH)
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="Carrier",
        staging_table="[stg].[Carrier]",
        primary_watermark_key=("logistics", "Carrier"),
        header_watermark_key=None,
        strategy="FULL_HASH",
        hash_mode="single",
        select_sql_template="""
            SELECT
                ca.[CarrierID],
                ca.[CarrierCode],
                ca.[CarrierName],
                ca.[CarrierType],
                ca.[IsActive],
                ca.[ModifiedAtUtc]
            FROM [logistics].[Carrier] AS ca
            WHERE {WHERE_CLAUSE}
            ORDER BY ca.[CarrierID] ASC;
        """,
        staging_data_columns=(
            "SourceCarrierID",
            "CarrierCode",
            "CarrierName",
            "CarrierType",
            "IsActive",
            "SourceModifiedAtUtc",
        ),
        hash_col_indices=(1, 2, 3, 4),
    ),
    # ------------------------------------------------------------------
    # 6. sales.SalesOrder + sales.SalesOrderLine -> stg.SalesOrderLine
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="SalesOrderLine",
        staging_table="[stg].[SalesOrderLine]",
        primary_watermark_key=("sales", "SalesOrderLine"),
        header_watermark_key=("sales", "SalesOrder"),
        strategy="COMPOSITE_TS_PK",
        hash_mode="single",
        select_sql_template="""
            SELECT
                sol.[SourceSystemCode],
                so.[SalesOrderID],
                sol.[SalesOrderLineID],
                so.[OrderNumber],
                so.[SourceOrderID],
                sol.[SourceOrderLineID],
                sol.[LineNumber],
                c.[CustomerCode],
                p.[ProductCode],
                dc.[CentreCode] AS [OrderCentreCode],
                so.[OrderDate],
                so.[RequiredDeliveryDate],
                so.[OrderStatus],
                so.[CurrencyCode],
                sol.[OrderedQuantity],
                sol.[UnitPrice],
                sol.[DiscountRate],
                sol.[DiscountAmount],
                sol.[GrossLineAmount],
                sol.[NetLineTotal],
                so.[TaxTotalAmount]   AS [HeaderTaxTotalAmount],
                so.[OrderTotalAmount] AS [HeaderOrderTotalAmount],
                so.[IsDeleted]        AS [IsOrderDeleted],
                sol.[IsDeleted]       AS [IsLineDeleted],
                CASE WHEN so.[ModifiedAtUtc] >= sol.[ModifiedAtUtc]
                     THEN so.[ModifiedAtUtc] ELSE sol.[ModifiedAtUtc] END AS [SourceModifiedAtUtc],
                /* Trailing watermark tracking cols (not inserted into stg): */
                so.[ModifiedAtUtc]    AS [_HeaderModifiedAtUtc],
                so.[SalesOrderID]     AS [_HeaderPK],
                sol.[ModifiedAtUtc]   AS [_LineModifiedAtUtc],
                sol.[SalesOrderLineID] AS [_LinePK]
            FROM [sales].[SalesOrderLine] AS sol
            INNER JOIN [sales].[SalesOrder] AS so
                ON so.[SalesOrderID] = sol.[SalesOrderID]
            LEFT JOIN [core].[Customer] AS c
                ON c.[CustomerID] = so.[CustomerID]
            LEFT JOIN [core].[Product] AS p
                ON p.[ProductID] = sol.[ProductID]
            LEFT JOIN [core].[DistributionCentre] AS dc
                ON dc.[DistributionCentreID] = so.[DistributionCentreID]
            WHERE {WHERE_CLAUSE}
            ORDER BY sol.[SalesOrderLineID] ASC;
        """,
        staging_data_columns=(
            "SourceSystemCode",
            "SalesOrderID",
            "SalesOrderLineID",
            "OrderNumber",
            "SourceOrderID",
            "SourceOrderLineID",
            "LineNumber",
            "CustomerCode",
            "ProductCode",
            "OrderCentreCode",
            "OrderDate",
            "RequiredDeliveryDate",
            "OrderStatus",
            "CurrencyCode",
            "OrderedQuantity",
            "UnitPrice",
            "DiscountRate",
            "DiscountAmount",
            "GrossLineAmount",
            "NetLineTotal",
            "HeaderTaxTotalAmount",
            "HeaderOrderTotalAmount",
            "IsOrderDeleted",
            "IsLineDeleted",
            "SourceModifiedAtUtc",
        ),
        hash_col_indices=tuple(range(0, 24)),
        header_ts_expr="so.[ModifiedAtUtc]",
        header_pk_expr="so.[SalesOrderID]",
        line_ts_expr="sol.[ModifiedAtUtc]",
        line_pk_expr="sol.[SalesOrderLineID]",
        trailing_wm_cols=4,
    ),
    # ------------------------------------------------------------------
    # 7. procurement.PurchaseOrder + PurchaseOrderLine -> stg.PurchaseOrderLine
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="PurchaseOrderLine",
        staging_table="[stg].[PurchaseOrderLine]",
        primary_watermark_key=("procurement", "PurchaseOrderLine"),
        header_watermark_key=("procurement", "PurchaseOrder"),
        strategy="COMPOSITE_TS_PK",
        hash_mode="single",
        select_sql_template="""
            SELECT
                pol.[SourceSystemCode],
                po.[PurchaseOrderID],
                pol.[PurchaseOrderLineID],
                po.[PurchaseOrderNumber],
                po.[SourcePurchaseOrderID],
                pol.[SourcePurchaseOrderLineID],
                pol.[LineNumber],
                s.[SupplierCode],
                p.[ProductCode],
                dc.[CentreCode] AS [OrderCentreCode],
                po.[OrderDate],
                po.[ExpectedDeliveryDate],
                po.[OrderStatus],
                po.[CurrencyCode],
                pol.[OrderedQuantity],
                pol.[UnitCost],
                pol.[DiscountRate],
                pol.[DiscountAmount],
                pol.[GrossLineAmount],
                pol.[NetLineTotal],
                po.[TaxTotalAmount]   AS [HeaderTaxTotalAmount],
                po.[OrderTotalAmount] AS [HeaderOrderTotalAmount],
                po.[IsDeleted]        AS [IsOrderDeleted],
                pol.[IsDeleted]       AS [IsLineDeleted],
                CASE WHEN po.[ModifiedAtUtc] >= pol.[ModifiedAtUtc]
                     THEN po.[ModifiedAtUtc] ELSE pol.[ModifiedAtUtc] END AS [SourceModifiedAtUtc],
                po.[ModifiedAtUtc]       AS [_HeaderModifiedAtUtc],
                po.[PurchaseOrderID]     AS [_HeaderPK],
                pol.[ModifiedAtUtc]      AS [_LineModifiedAtUtc],
                pol.[PurchaseOrderLineID] AS [_LinePK]
            FROM [procurement].[PurchaseOrderLine] AS pol
            INNER JOIN [procurement].[PurchaseOrder] AS po
                ON po.[PurchaseOrderID] = pol.[PurchaseOrderID]
            LEFT JOIN [core].[Supplier] AS s
                ON s.[SupplierID] = po.[SupplierID]
            LEFT JOIN [core].[Product] AS p
                ON p.[ProductID] = pol.[ProductID]
            LEFT JOIN [core].[DistributionCentre] AS dc
                ON dc.[DistributionCentreID] = po.[DistributionCentreID]
            WHERE {WHERE_CLAUSE}
            ORDER BY pol.[PurchaseOrderLineID] ASC;
        """,
        staging_data_columns=(
            "SourceSystemCode",
            "PurchaseOrderID",
            "PurchaseOrderLineID",
            "PurchaseOrderNumber",
            "SourcePurchaseOrderID",
            "SourcePurchaseOrderLineID",
            "LineNumber",
            "SupplierCode",
            "ProductCode",
            "OrderCentreCode",
            "OrderDate",
            "ExpectedDeliveryDate",
            "OrderStatus",
            "CurrencyCode",
            "OrderedQuantity",
            "UnitCost",
            "DiscountRate",
            "DiscountAmount",
            "GrossLineAmount",
            "NetLineTotal",
            "HeaderTaxTotalAmount",
            "HeaderOrderTotalAmount",
            "IsOrderDeleted",
            "IsLineDeleted",
            "SourceModifiedAtUtc",
        ),
        hash_col_indices=tuple(range(0, 24)),
        header_ts_expr="po.[ModifiedAtUtc]",
        header_pk_expr="po.[PurchaseOrderID]",
        line_ts_expr="pol.[ModifiedAtUtc]",
        line_pk_expr="pol.[PurchaseOrderLineID]",
        trailing_wm_cols=4,
    ),
    # ------------------------------------------------------------------
    # 8. procurement.PurchaseReceipt + PurchaseReceiptLine -> stg.PurchaseReceiptLine
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="PurchaseReceiptLine",
        staging_table="[stg].[PurchaseReceiptLine]",
        primary_watermark_key=("procurement", "PurchaseReceiptLine"),
        header_watermark_key=("procurement", "PurchaseReceipt"),
        strategy="COMPOSITE_TS_PK",
        hash_mode="single",
        select_sql_template="""
            SELECT
                prl.[SourceSystemCode],
                pr.[PurchaseReceiptID],
                prl.[PurchaseReceiptLineID],
                prl.[PurchaseOrderID],
                prl.[PurchaseOrderLineID],
                pr.[ReceiptNumber],
                po.[PurchaseOrderNumber],
                prl.[SourceReceiptLineID],
                prl.[LineNumber],
                s.[SupplierCode],
                p.[ProductCode],
                dc.[CentreCode] AS [OrderCentreCode],
                po.[OrderDate],
                po.[ExpectedDeliveryDate],
                pr.[ReceiptDate],
                prl.[ExpiryDate],
                prl.[LotNumber],
                pr.[ReceiptStatus],
                pr.[SupplierDeliveryNote],
                prl.[ReceivedQuantity],
                prl.[AcceptedQuantity],
                prl.[RejectedQuantity],
                prl.[RejectionReason],
                pr.[IsDeleted]  AS [IsReceiptDeleted],
                prl.[IsDeleted] AS [IsLineDeleted],
                po.[IsDeleted]  AS [IsOrderDeleted],
                CASE WHEN pr.[ModifiedAtUtc] >= prl.[ModifiedAtUtc]
                     THEN pr.[ModifiedAtUtc] ELSE prl.[ModifiedAtUtc] END AS [SourceModifiedAtUtc],
                pr.[ModifiedAtUtc]         AS [_HeaderModifiedAtUtc],
                pr.[PurchaseReceiptID]     AS [_HeaderPK],
                prl.[ModifiedAtUtc]        AS [_LineModifiedAtUtc],
                prl.[PurchaseReceiptLineID] AS [_LinePK]
            FROM [procurement].[PurchaseReceiptLine] AS prl
            INNER JOIN [procurement].[PurchaseReceipt] AS pr
                ON pr.[PurchaseReceiptID] = prl.[PurchaseReceiptID]
            INNER JOIN [procurement].[PurchaseOrder] AS po
                ON po.[PurchaseOrderID] = prl.[PurchaseOrderID]
            INNER JOIN [procurement].[PurchaseOrderLine] AS pol
                ON pol.[PurchaseOrderLineID] = prl.[PurchaseOrderLineID]
            LEFT JOIN [core].[Supplier] AS s
                ON s.[SupplierID] = po.[SupplierID]
            LEFT JOIN [core].[Product] AS p
                ON p.[ProductID] = pol.[ProductID]
            LEFT JOIN [core].[DistributionCentre] AS dc
                ON dc.[DistributionCentreID] = po.[DistributionCentreID]
            WHERE {WHERE_CLAUSE}
            ORDER BY prl.[PurchaseReceiptLineID] ASC;
        """,
        staging_data_columns=(
            "SourceSystemCode",
            "PurchaseReceiptID",
            "PurchaseReceiptLineID",
            "PurchaseOrderID",
            "PurchaseOrderLineID",
            "ReceiptNumber",
            "PurchaseOrderNumber",
            "SourceReceiptLineID",
            "LineNumber",
            "SupplierCode",
            "ProductCode",
            "OrderCentreCode",
            "OrderDate",
            "ExpectedDeliveryDate",
            "ReceiptDate",
            "ExpiryDate",
            "LotNumber",
            "ReceiptStatus",
            "SupplierDeliveryNote",
            "ReceivedQuantity",
            "AcceptedQuantity",
            "RejectedQuantity",
            "RejectionReason",
            "IsReceiptDeleted",
            "IsLineDeleted",
            "IsOrderDeleted",
            "SourceModifiedAtUtc",
        ),
        hash_col_indices=tuple(range(0, 26)),
        header_ts_expr="pr.[ModifiedAtUtc]",
        header_pk_expr="pr.[PurchaseReceiptID]",
        line_ts_expr="prl.[ModifiedAtUtc]",
        line_pk_expr="prl.[PurchaseReceiptLineID]",
        trailing_wm_cols=4,
    ),
    # ------------------------------------------------------------------
    # 9. inventory.InventoryTransaction -> stg.InventoryTransaction (MONOTONIC_PK)
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="InventoryTransaction",
        staging_table="[stg].[InventoryTransaction]",
        primary_watermark_key=("inventory", "InventoryTransaction"),
        header_watermark_key=None,
        strategy="MONOTONIC_PK",
        hash_mode="none",
        select_sql_template="""
            SELECT
                it.[InventoryTransactionID],
                it.[InventoryLotID],
                p.[ProductCode],
                dc.[CentreCode],
                il.[LotNumber],
                il.[ExpiryDate],
                il.[IsSystemGenerated] AS [IsSystemGeneratedLot],
                it.[MovementType],
                it.[QuantityChange],
                it.[SourceDocumentType],
                it.[SourceDocumentID],
                it.[SourceDocumentLineID],
                it.[PostingReference],
                it.[OccurredAtUtc],
                it.[PostedAtUtc],
                it.[CreatedBy],
                it.[Notes],
                it.[InventoryTransactionID] AS [_LinePK]
            FROM [inventory].[InventoryTransaction] AS it
            INNER JOIN [inventory].[InventoryLot] AS il
                ON il.[InventoryLotID] = it.[InventoryLotID]
            LEFT JOIN [core].[Product] AS p
                ON p.[ProductID] = il.[ProductID]
            LEFT JOIN [core].[DistributionCentre] AS dc
                ON dc.[DistributionCentreID] = il.[DistributionCentreID]
            WHERE {WHERE_CLAUSE}
            ORDER BY it.[InventoryTransactionID] ASC;
        """,
        staging_data_columns=(
            "InventoryTransactionID",
            "InventoryLotID",
            "ProductCode",
            "CentreCode",
            "LotNumber",
            "ExpiryDate",
            "IsSystemGeneratedLot",
            "MovementType",
            "QuantityChange",
            "SourceDocumentType",
            "SourceDocumentID",
            "SourceDocumentLineID",
            "PostingReference",
            "OccurredAtUtc",
            "PostedAtUtc",
            "CreatedBy",
            "Notes",
        ),
        line_pk_expr="it.[InventoryTransactionID]",
        trailing_wm_cols=1,
    ),
    # ------------------------------------------------------------------
    # 10. logistics.Delivery + DeliveryLine -> stg.DeliveryLine
    # ------------------------------------------------------------------
    StagingTargetSpec(
        name="DeliveryLine",
        staging_table="[stg].[DeliveryLine]",
        primary_watermark_key=("logistics", "DeliveryLine"),
        header_watermark_key=("logistics", "Delivery"),
        strategy="COMPOSITE_TS_PK",
        hash_mode="single",
        select_sql_template="""
            SELECT
                dl.[SourceSystemCode],
                d.[DeliveryID],
                dl.[DeliveryLineID],
                d.[DeliveryNumber],
                d.[SalesOrderID],
                dl.[SalesOrderLineID],
                so.[OrderNumber],
                dl.[SourceDeliveryLineID],
                dl.[LineNumber],
                c.[CustomerCode],
                p.[ProductCode],
                dc.[CentreCode] AS [FulfillingCentreCode],
                ca.[CarrierCode],
                v.[VehicleCode],
                il.[LotNumber],
                d.[RouteCode],
                d.[StopSequence],
                so.[OrderDate],
                d.[PlannedDeliveryDate],
                d.[DispatchedAtUtc],
                d.[DeliveredAtUtc],
                d.[DeliveryStatus],
                d.[ProofOfDeliveryRef],
                d.[ReceivedByName],
                d.[FailureReason],
                dl.[LineExceptionReason],
                dl.[PlannedQuantity],
                dl.[DispatchedQuantity],
                dl.[DeliveredQuantity],
                dl.[ReturnedQuantity],
                d.[IsDeleted]  AS [IsDeliveryDeleted],
                dl.[IsDeleted] AS [IsLineDeleted],
                CASE WHEN d.[ModifiedAtUtc] >= dl.[ModifiedAtUtc]
                     THEN d.[ModifiedAtUtc] ELSE dl.[ModifiedAtUtc] END AS [SourceModifiedAtUtc],
                d.[ModifiedAtUtc]   AS [_HeaderModifiedAtUtc],
                d.[DeliveryID]      AS [_HeaderPK],
                dl.[ModifiedAtUtc]  AS [_LineModifiedAtUtc],
                dl.[DeliveryLineID] AS [_LinePK]
            FROM [logistics].[DeliveryLine] AS dl
            INNER JOIN [logistics].[Delivery] AS d
                ON d.[DeliveryID] = dl.[DeliveryID]
            INNER JOIN [sales].[SalesOrder] AS so
                ON so.[SalesOrderID] = d.[SalesOrderID]
            INNER JOIN [sales].[SalesOrderLine] AS sol
                ON sol.[SalesOrderLineID] = dl.[SalesOrderLineID]
            LEFT JOIN [core].[Customer] AS c
                ON c.[CustomerID] = d.[CustomerID]
            LEFT JOIN [core].[Product] AS p
                ON p.[ProductID] = sol.[ProductID]
            LEFT JOIN [core].[DistributionCentre] AS dc
                ON dc.[DistributionCentreID] = d.[DistributionCentreID]
            LEFT JOIN [logistics].[Carrier] AS ca
                ON ca.[CarrierID] = d.[CarrierID]
            LEFT JOIN [logistics].[Vehicle] AS v
                ON v.[VehicleID] = d.[VehicleID]
            LEFT JOIN [inventory].[InventoryLot] AS il
                ON il.[InventoryLotID] = dl.[InventoryLotID]
            WHERE {WHERE_CLAUSE}
            ORDER BY dl.[DeliveryLineID] ASC;
        """,
        staging_data_columns=(
            "SourceSystemCode",
            "DeliveryID",
            "DeliveryLineID",
            "DeliveryNumber",
            "SalesOrderID",
            "SalesOrderLineID",
            "OrderNumber",
            "SourceDeliveryLineID",
            "LineNumber",
            "CustomerCode",
            "ProductCode",
            "FulfillingCentreCode",
            "CarrierCode",
            "VehicleCode",
            "LotNumber",
            "RouteCode",
            "StopSequence",
            "OrderDate",
            "PlannedDeliveryDate",
            "DispatchedAtUtc",
            "DeliveredAtUtc",
            "DeliveryStatus",
            "ProofOfDeliveryRef",
            "ReceivedByName",
            "FailureReason",
            "LineExceptionReason",
            "PlannedQuantity",
            "DispatchedQuantity",
            "DeliveredQuantity",
            "ReturnedQuantity",
            "IsDeliveryDeleted",
            "IsLineDeleted",
            "SourceModifiedAtUtc",
        ),
        hash_col_indices=tuple(range(0, 32)),
        header_ts_expr="d.[ModifiedAtUtc]",
        header_pk_expr="d.[DeliveryID]",
        line_ts_expr="dl.[ModifiedAtUtc]",
        line_pk_expr="dl.[DeliveryLineID]",
        trailing_wm_cols=4,
    ),
)


def get_target_specs() -> tuple[StagingTargetSpec, ...]:
    """Return the ordered tuple of all 10 staging target specifications."""
    return ALL_STAGING_TARGETS
