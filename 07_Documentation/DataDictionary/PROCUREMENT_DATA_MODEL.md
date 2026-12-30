# Procurement Schema Design Document (`DE_FOOD_SOURCE`)

- **Schema:** `procurement`
- **Objects:** `PurchaseOrder`, `PurchaseOrderLine`, `PurchaseReceipt`, `PurchaseReceiptLine`, `vw_PurchaseOrderReconciliation`
- **Target scale:** ~200,000 purchase orders / ~1,000,000 purchase order lines (+ partial receipts)
- **Prerequisites:** Core baseline (`core.Supplier`, `core.DistributionCentre`, `core.Product`)

---

## 1. Entity Relationship Diagram

```mermaid
erDiagram
    Supplier ||--o{ PurchaseOrder : "supplies (FK_PurchaseOrder_Supplier)"
    DistributionCentre ||--o{ PurchaseOrder : "receives (FK_PurchaseOrder_DistributionCentre)"
    PurchaseOrder ||--|{ PurchaseOrderLine : "contains (FK_PurchaseOrderLine_PurchaseOrder)"
    Product ||--o{ PurchaseOrderLine : "ordered as (FK_PurchaseOrderLine_Product)"
    PurchaseOrder ||--o{ PurchaseReceipt : "fulfilled by (FK_PurchaseReceipt_PurchaseOrder)"
    PurchaseReceipt ||--|{ PurchaseReceiptLine : "records (FK_PurchaseReceiptLine_ReceiptOrder)"
    PurchaseOrderLine ||--o{ PurchaseReceiptLine : "received via (FK_PurchaseReceiptLine_OrderLine)"

    PurchaseOrder {
        bigint PurchaseOrderID PK
        varchar(30) SourceSystemCode UK
        varchar(50) SourcePurchaseOrderID UK
        varchar(40) PurchaseOrderNumber UK
        int SupplierID FK
        int DistributionCentreID FK
        date OrderDate
        date ExpectedDeliveryDate
        varchar(25) OrderStatus
        char(3) CurrencyCode
        decimal(19_4) SubTotalAmount
        decimal(19_4) DiscountTotalAmount
        decimal(19_4) TaxTotalAmount
        decimal(19_4) OrderTotalAmount
        bit IsDeleted
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    PurchaseOrderLine {
        bigint PurchaseOrderLineID PK
        bigint PurchaseOrderID FK
        int LineNumber UK
        varchar(30) SourceSystemCode UK
        varchar(60) SourcePurchaseOrderLineID UK
        int ProductID FK
        decimal(18_3) OrderedQuantity
        decimal(19_4) UnitCost
        decimal(5_4) DiscountRate
        decimal(19_4) DiscountAmount
        decimal(19_4) GrossLineAmount
        decimal(19_4) NetLineTotal
        bit IsDeleted
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    PurchaseReceipt {
        bigint PurchaseReceiptID PK
        varchar(30) SourceSystemCode UK
        varchar(50) SourceReceiptID UK
        varchar(40) ReceiptNumber UK
        bigint PurchaseOrderID FK
        date ReceiptDate
        varchar(60) SupplierDeliveryNote
        varchar(20) ReceiptStatus
        bit IsDeleted
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    PurchaseReceiptLine {
        bigint PurchaseReceiptLineID PK
        bigint PurchaseReceiptID FK
        bigint PurchaseOrderID FK
        bigint PurchaseOrderLineID FK
        int LineNumber UK
        varchar(30) SourceSystemCode UK
        varchar(60) SourceReceiptLineID UK
        decimal(18_3) ReceivedQuantity
        decimal(18_3) AcceptedQuantity
        decimal(18_3) RejectedQuantity
        varchar(200) RejectionReason
        varchar(50) LotNumber
        date ExpiryDate
        bit IsDeleted
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }
```

---

## 2. Business Rules & Design Decisions

### 2.1 Cross-Table Receipt-to-Order Integrity (Composite Foreign Keys)
A naive single-column FK on `PurchaseReceiptLine.PurchaseOrderLineID` allows a receipt belonging to PO #1 to accidentally record a receipt line against PO #2. To prevent this structurally:
- `PurchaseOrderLine` exposes `UQ_PurchaseOrderLine_OrderAndLine (PurchaseOrderID, PurchaseOrderLineID)`.
- `PurchaseReceipt` exposes `UQ_PurchaseReceipt_ReceiptAndOrder (PurchaseReceiptID, PurchaseOrderID)`.
- `PurchaseReceiptLine` stores `PurchaseOrderID` and enforces **both** composite FKs:
  - `FK_PurchaseReceiptLine_ReceiptOrder (PurchaseReceiptID, PurchaseOrderID)`
  - `FK_PurchaseReceiptLine_OrderLine (PurchaseOrderID, PurchaseOrderLineID)`

This mathematically guarantees that every receipt line belongs to the exact same `PurchaseOrderID` as its receipt header **with zero trigger overhead**.

### 2.2 Partial Receipts, Accepted/Rejected & Over-Receipt Policy
- One `PurchaseOrder` may have zero, one, or many `PurchaseReceipt` records.
- Every `PurchaseReceiptLine` enforces `ReceivedQuantity = AcceptedQuantity + RejectedQuantity` with `ReceivedQuantity > 0`, `AcceptedQuantity >= 0`, `RejectedQuantity >= 0`.
- **Over-acceptance:** Total `AcceptedQuantity` across multiple receipts should not exceed `OrderedQuantity` without an approved tolerance policy. Rather than adding a row-by-row trigger that penalizes bulk loads, `procurement.vw_PurchaseOrderReconciliation` aggregates all non-deleted, non-cancelled receipts and flags `IsOverAccepted = 1` / `DerivedReceiptStatus = 'OverAccepted'`. Operational receipt stored procedures (Phase 5) or ETL QA tests enforce the hard gate before posting.

### 2.3 Order Status Lifecycle (Cancelled, Closed, Partially Received)
Allowed `OrderStatus` values: `'Draft'`, `'Submitted'`, `'Approved'`, `'PartiallyReceived'`, `'FullyReceived'`, `'Closed'`, `'Cancelled'`.
- **`Cancelled`:** No further receipts should be posted; existing cancelled orders return `DerivedReceiptStatus = 'Cancelled'` in the reconciliation view.
- **`PartiallyReceived`:** One or more active receipts exist with `0 < TotalAcceptedQty < TotalOrderedQty`.
- **`Closed`:** Short-closed or financially finalized POs (even when `TotalAcceptedQty < TotalOrderedQty`).
- **`core.Product.PrimarySupplierID`:** Treated as default/preferred supplier only — `PurchaseOrder.SupplierID` may reference any valid `core.Supplier` row for alternate/secondary sourcing.

### 2.4 Financial, Discount, Tax & `ModifiedAtUtc` Semantics
- **Precision:** `DECIMAL(19,4)` money, `DECIMAL(18,3)` quantities, `DECIMAL(5,4)` discount rates.
- **Discounts:** `DiscountAmount` is authoritative for `PERSISTED` computed `NetLineTotal`; `DiscountRate` records percentage rate when applicable.
- **Tax & Header Totals:** `OrderTotalAmount = (SubTotalAmount - DiscountTotalAmount) + TaxTotalAmount` enforced by `CK_PurchaseOrder_HeaderTotalMath`; header-vs-line sums reconciled in `procurement.vw_PurchaseOrderReconciliation`.
- **`ModifiedAtUtc`:** Default `SYSUTCDATETIME()` fires on `INSERT` only; ETL/application `UPDATE` and soft-delete (`IsDeleted = 1`) must set `ModifiedAtUtc = SYSUTCDATETIME()` explicitly. `RowVer` provides a guaranteed monotonic token.
- **`QUOTED_IDENTIFIER ON`:** Required for `INSERT`/`UPDATE` on tables with indexes including persisted computed columns (`IX_PurchaseOrderLine_ProductID`).

---

## 3. Deployment & Verification

Deployment is **fail-fast (`:on error exit`) and idempotently rerunnable — not single-transaction atomic** across `GO` batches. Never deploy to `DE_FOOD_SOURCE` without explicit approval (`AllowLiveDeploy="YES"`).

Run from the repository root:

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveDeploy="NO" -i "01_Database\Source\Migrations\002_procurement_schema_deploy.sql"
```

Standalone read-only verification:

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -i "01_Database\Source\Migrations\verify_procurement_schema.sql"
```
