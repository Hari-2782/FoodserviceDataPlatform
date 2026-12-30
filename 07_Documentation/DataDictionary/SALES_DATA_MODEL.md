# Sales Schema Design Document (`DE_FOOD_SOURCE`)

- **Schema:** `sales`
- **Objects:** `sales.SalesOrder`, `sales.SalesOrderLine`, `sales.vw_SalesOrderReconciliation`
- **Target scale:** ~1,000,000 orders / ~5,000,000 order lines (scalable via `BIGINT` PKs)
- **Prerequisite:** Core baseline (`core.DistributionCentre`, `core.Customer`, `core.Product`)

---

## 1. Entity Relationship Diagram

```mermaid
erDiagram
    Customer ||--o{ SalesOrder : "places (FK_SalesOrder_Customer)"
    DistributionCentre ||--o{ SalesOrder : "fulfils (FK_SalesOrder_DistributionCentre)"
    SalesOrder ||--|{ SalesOrderLine : "contains (FK_SalesOrderLine_SalesOrder)"
    Product ||--o{ SalesOrderLine : "ordered as (FK_SalesOrderLine_Product)"

    SalesOrder {
        bigint SalesOrderID PK
        varchar(30) SourceSystemCode UK
        varchar(50) SourceOrderID UK
        varchar(40) OrderNumber UK
        bigint CustomerID FK
        int DistributionCentreID FK
        date OrderDate
        date RequiredDeliveryDate
        varchar(20) OrderStatus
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

    SalesOrderLine {
        bigint SalesOrderLineID PK
        bigint SalesOrderID FK
        int LineNumber UK
        varchar(30) SourceSystemCode UK
        varchar(60) SourceOrderLineID UK
        int ProductID FK
        decimal(18_3) OrderedQuantity
        decimal(19_4) UnitPrice
        decimal(5_4) DiscountRate
        decimal(19_4) DiscountAmount
        decimal(19_4) GrossLineAmount
        decimal(19_4) NetLineTotal
        bit IsDeleted
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }
```

---

## 2. Key Architectural Decisions

| Topic | Decision | Rationale |
|---|---|---|
| **Primary keys** | `BIGINT IDENTITY(1,1)` | Supports 1M–5M+ initial rows and unbounded long-term growth without integer overflow. |
| **FK alignment** | `CustomerID BIGINT`, `DistributionCentreID INT`, `ProductID INT` | Matches the verified `core.*` baseline PK data types exactly. |
| **Idempotent ingestion keys** | `UNIQUE (SourceSystemCode, SourceOrderID)` and `UNIQUE (SourceSystemCode, SourceOrderLineID)` plus `UNIQUE (OrderNumber)` and `UNIQUE (SalesOrderID, LineNumber)` | Enables safe retries, CDC/upsert merges, and duplicate detection in staging/ETL. |
| **Financial precision** | `DECIMAL(19,4)` for money, `DECIMAL(18,3)` for quantities, `DECIMAL(5,4)` for discount rates | Eliminates floating-point rounding drift and aligns with ERP accounting precision. |
| **Order status strategy** | `VARCHAR(20)` + `CHECK` constraint (`Pending`, `Confirmed`, `Picking`, `Dispatched`, `Delivered`, `Cancelled`, `Returned`) | Matches `core.Customer.CK_Customer_Type` pattern; avoids join overhead at 1M+ rows. |
| **Line-total integrity** | `PERSISTED` computed columns (`GrossLineAmount`, `NetLineTotal`) | Guarantees exact per-line math without triggers. |
| **Order-total strategy** | Stored summary columns on header + `CHECK` for header math + read-only `sales.vw_SalesOrderReconciliation` view | Avoids row-by-row trigger overhead during bulk loads (~5 GB SQL Server max memory) while preserving realistic header totals for QA/variance checks. |
| **Incremental ETL** | `CreatedAtUtc`, `ModifiedAtUtc` (`DATETIME2(3)` UTC), `RowVer` (`ROWVERSION`), and `IsDeleted` soft-delete flag | Supports reliable watermark extraction, same-millisecond tie-breaking, and downstream SCD/fact loads. |

### 2.1 Discount Calculation Semantics

- **`DiscountAmount`** (`DECIMAL(19,4)`) is the **authoritative** monetary discount subtracted in `NetLineTotal` and reconciled against `SalesOrder.DiscountTotalAmount`.
- **`DiscountRate`** (`DECIMAL(5,4)`, range `0.0000`–`1.0000`) records the percentage rate applied (when percentage-based). Fixed-amount discounts may leave `DiscountRate = 0`.
- ETL/QA should validate `ABS(DiscountAmount - ROUND(GrossLineAmount * DiscountRate, 4))` when `DiscountRate > 0`, allowing controlled rounding tolerance or explicit fixed-discount exceptions.

### 2.2 `ModifiedAtUtc` Maintenance Policy

- `DEFAULT (SYSUTCDATETIME())` populates `ModifiedAtUtc` on **`INSERT` only**.
- Every **`UPDATE` or soft-delete (`IsDeleted = 1`)** executed by ETL or operational scripts **must explicitly set `ModifiedAtUtc = SYSUTCDATETIME()`**.
- No `AFTER UPDATE` trigger is attached to preserve bulk-load throughput on the 1M/5M row target volume. `RowVer` provides a guaranteed monotonic fallback for change detection.

---

## 3. Data Dictionary

### 3.1 `sales.SalesOrder` (18 columns)

| # | Column | Type | Null | Default / Special | Key / Constraint |
|---:|---|---|:---:|---|---|
| 1 | `SalesOrderID` | `bigint` | NO | `IDENTITY(1,1)` | `PK_SalesOrder` |
| 2 | `SourceSystemCode` | `varchar(30)` | NO | `'ERP_OPS'` | `UQ_SalesOrder_SourceKey` (1) |
| 3 | `SourceOrderID` | `varchar(50)` | NO | — | `UQ_SalesOrder_SourceKey` (2) |
| 4 | `OrderNumber` | `varchar(40)` | NO | — | `UQ_SalesOrder_OrderNumber` |
| 5 | `CustomerID` | `bigint` | NO | — | `FK_SalesOrder_Customer` |
| 6 | `DistributionCentreID` | `int` | NO | — | `FK_SalesOrder_DistributionCentre` |
| 7 | `OrderDate` | `date` | NO | — | — |
| 8 | `RequiredDeliveryDate` | `date` | NO | — | `CK_SalesOrder_RequiredDeliveryDate` |
| 9 | `OrderStatus` | `varchar(20)` | NO | `'Pending'` | `CK_SalesOrder_OrderStatus` |
| 10 | `CurrencyCode` | `char(3)` | NO | `'LKR'` | `CK_SalesOrder_CurrencyCode` |
| 11 | `SubTotalAmount` | `decimal(19,4)` | NO | `0` | `CK_SalesOrder_SubTotalAmount` |
| 12 | `DiscountTotalAmount` | `decimal(19,4)` | NO | `0` | `CK_SalesOrder_DiscountTotalAmount` |
| 13 | `TaxTotalAmount` | `decimal(19,4)` | NO | `0` | `CK_SalesOrder_TaxTotalAmount` |
| 14 | `OrderTotalAmount` | `decimal(19,4)` | NO | `0` | `CK_SalesOrder_OrderTotalAmount`, `CK_SalesOrder_HeaderTotalMath` |
| 15 | `IsDeleted` | `bit` | NO | `0` | Soft-delete flag |
| 16 | `CreatedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Audit UTC |
| 17 | `ModifiedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Watermark UTC |
| 18 | `RowVer` | `rowversion` | NO | Auto-generated | Monotonic change token |

### 3.2 `sales.SalesOrderLine` (16 columns)

| # | Column | Type | Null | Default / Special | Key / Constraint |
|---:|---|---|:---:|---|---|
| 1 | `SalesOrderLineID` | `bigint` | NO | `IDENTITY(1,1)` | `PK_SalesOrderLine` |
| 2 | `SalesOrderID` | `bigint` | NO | — | `FK_SalesOrderLine_SalesOrder`, `UQ_SalesOrderLine_OrderLineNumber` (1) |
| 3 | `LineNumber` | `int` | NO | — | `UQ_SalesOrderLine_OrderLineNumber` (2), `CK_SalesOrderLine_LineNumber` |
| 4 | `SourceSystemCode` | `varchar(30)` | NO | `'ERP_OPS'` | `UQ_SalesOrderLine_SourceKey` (1) |
| 5 | `SourceOrderLineID` | `varchar(60)` | NO | — | `UQ_SalesOrderLine_SourceKey` (2) |
| 6 | `ProductID` | `int` | NO | — | `FK_SalesOrderLine_Product` |
| 7 | `OrderedQuantity` | `decimal(18,3)` | NO | — | `CK_SalesOrderLine_OrderedQuantity` (`> 0`) |
| 8 | `UnitPrice` | `decimal(19,4)` | NO | — | `CK_SalesOrderLine_UnitPrice` (`>= 0`) |
| 9 | `DiscountRate` | `decimal(5,4)` | NO | `0` | `CK_SalesOrderLine_DiscountRate` (`0..1`) |
| 10 | `DiscountAmount` | `decimal(19,4)` | NO | `0` | `CK_SalesOrderLine_DiscountAmount` (`0..Gross`) |
| 11 | `GrossLineAmount` | `decimal(19,4)` | YES | `PERSISTED` computed | `ROUND(OrderedQuantity * UnitPrice, 4)` |
| 12 | `NetLineTotal` | `decimal(19,4)` | YES | `PERSISTED` computed | `ROUND((OrderedQuantity * UnitPrice) - DiscountAmount, 4)` |
| 13 | `IsDeleted` | `bit` | NO | `0` | Soft-delete flag |
| 14 | `CreatedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Audit UTC |
| 15 | `ModifiedAtUtc` | `datetime2(3)` | NO | `SYSUTCDATETIME()` | Watermark UTC |
| 16 | `RowVer` | `rowversion` | NO | Auto-generated | Monotonic change token |

---

## 4. Index Strategy

| Table | Index Name | Keys & Includes | Access Pattern |
|---|---|---|---|
| `SalesOrder` | `IX_SalesOrder_OrderDate_Status` | `(OrderDate, OrderStatus)` INCLUDE `(CustomerID, DistributionCentreID, OrderTotalAmount)` | Date-range executive & ops dashboards |
| `SalesOrder` | `IX_SalesOrder_CustomerID_OrderDate` | `(CustomerID, OrderDate DESC)` INCLUDE `(OrderStatus, OrderTotalAmount)` | Customer order history & FK lookup |
| `SalesOrder` | `IX_SalesOrder_DistributionCentreID_OrderDate` | `(DistributionCentreID, OrderDate DESC)` | DC fulfillment workload & FK lookup |
| `SalesOrder` | `IX_SalesOrder_ModifiedAtUtc` | `(ModifiedAtUtc, SalesOrderID)` | Incremental ETL watermark extraction |
| `SalesOrderLine` | `IX_SalesOrderLine_ProductID` | `(ProductID)` INCLUDE `(OrderedQuantity, NetLineTotal, SalesOrderID)` | Product demand analytics & FK lookup |
| `SalesOrderLine` | `IX_SalesOrderLine_ModifiedAtUtc` | `(ModifiedAtUtc, SalesOrderLineID)` | Incremental ETL watermark extraction |

---

## 5. Deployment & Migration Strategy

1. Deploy only to `DE_FOOD_SOURCE_DEV` for validation; `001_sales_schema_deploy.sql` blocks `DE_FOOD_SOURCE` unless `AllowLiveDeploy="YES"` is explicitly passed.
2. Prerequisite gate verifies `core.Customer`, `core.DistributionCentre`, and `core.Product` exist before running `:r` includes.
3. Run from the repository root:

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveDeploy="NO" -i "01_Database\Source\Migrations\001_sales_schema_deploy.sql"
```

4. Standalone read-only verification:

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -i "01_Database\Source\Migrations\verify_sales_schema.sql"
```
