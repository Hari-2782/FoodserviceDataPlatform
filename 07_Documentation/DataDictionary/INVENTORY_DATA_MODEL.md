# Inventory Schema Design Document (`DE_FOOD_SOURCE`)

- **Schema:** `inventory`
- **Objects:** 6 tables, 1 stored procedure (`inventory.usp_PostPurchaseReceipt`), 1 reconciliation view (`inventory.vw_InventoryReconciliation`)
- **Target scale:** ~3,000,000 inventory transactions (scalable via `BIGINT` PKs)
- **Prerequisites:** Core baseline (`core.Product`, `core.DistributionCentre`) and Procurement schema (`procurement.PurchaseOrder`, `PurchaseOrderLine`, `PurchaseReceipt`, `PurchaseReceiptLine`)

---

## 1. Entity Relationship Diagram

```mermaid
erDiagram
    Product ||--o{ InventoryLot : "tracked as"
    DistributionCentre ||--o{ InventoryLot : "stores"
    InventoryLot ||--o| InventoryBalance : "current state"
    InventoryLot ||--o{ InventoryTransaction : "ledger movements"
    InventoryLot ||--o{ StockAdjustment : "adjusted by"
    DistributionCentre ||--o{ StockTransfer : "source DC"
    DistributionCentre ||--o{ StockTransfer : "destination DC"
    StockTransfer ||--|{ StockTransferLine : "contains"
    InventoryLot ||--o{ StockTransferLine : "source lot"
    InventoryLot ||--o{ StockTransferLine : "destination lot"

    InventoryLot {
        bigint InventoryLotID PK
        int ProductID FK
        int DistributionCentreID FK
        varchar(80) LotNumber UK
        date ExpiryDate
        bit IsSystemGenerated
        datetime2(3) CreatedAtUtc
    }

    InventoryBalance {
        bigint InventoryLotID PK_FK
        decimal(18_3) OnHandQuantity
        decimal(18_3) ReservedQuantity
        decimal(18_3) AvailableQuantity
        datetime2(3) LastMovementAtUtc
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    InventoryTransaction {
        bigint InventoryTransactionID PK
        bigint InventoryLotID FK
        varchar(30) MovementType
        decimal(18_3) QuantityChange
        varchar(30) SourceDocumentType
        bigint SourceDocumentID
        bigint SourceDocumentLineID
        varchar(120) PostingReference UK
        datetime2(3) OccurredAtUtc
        datetime2(3) PostedAtUtc
        nvarchar(128) CreatedBy
        nvarchar(500) Notes
    }

    StockAdjustment {
        bigint StockAdjustmentID PK
        varchar(40) AdjustmentNumber UK
        bigint InventoryLotID FK
        decimal(18_3) AdjustmentQuantity
        varchar(30) ReasonCode
        nvarchar(300) ReasonDescription
        varchar(20) AdjustmentStatus
        nvarchar(128) RequestedBy
        datetime2(3) RequestedAtUtc
        nvarchar(128) ApprovedBy
        datetime2(3) ApprovedAtUtc
        datetime2(3) PostedAtUtc
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    StockTransfer {
        bigint StockTransferID PK
        varchar(40) TransferNumber UK
        int SourceDistributionCentreID FK
        int DestinationDistributionCentreID FK
        varchar(20) TransferStatus
        date RequestedDate
        date ExpectedReceiptDate
        datetime2(3) DispatchedAtUtc
        datetime2(3) ReceivedAtUtc
        nvarchar(128) RequestedBy
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }

    StockTransferLine {
        bigint StockTransferLineID PK
        bigint StockTransferID FK
        int LineNumber UK
        bigint SourceInventoryLotID FK
        bigint DestinationInventoryLotID FK
        decimal(18_3) RequestedQuantity
        decimal(18_3) ShippedQuantity
        decimal(18_3) ReceivedQuantity
        datetime2(3) CreatedAtUtc
        datetime2(3) ModifiedAtUtc
        rowversion RowVer
    }
```

---

## 2. Table Summary & Business Rules

| Table | Purpose | Key Constraints |
|---|---|---|
| `inventory.InventoryLot` | Product/DC/lot identity & expiry traceability | `UQ (ProductID, DistributionCentreID, LotNumber)`, non-blank `LotNumber` |
| `inventory.InventoryBalance` | Current-state projection (1 row per lot) | `AvailableQuantity = OnHandQuantity - ReservedQuantity` (`PERSISTED`), `0 <= Reserved <= OnHand` |
| `inventory.InventoryTransaction` | Append-only signed stock movement ledger | `UQ (PostingReference)`, signed `QuantityChange` check per `MovementType`, non-zero qty |
| `inventory.StockAdjustment` | Lot-level quantity correction workflow | Non-zero qty, status enum, approval & posted timestamp consistency checks |
| `inventory.StockTransfer` | Inter-DC transfer header | `SourceDistributionCentreID <> DestinationDistributionCentreID`, status & date checks |
| `inventory.StockTransferLine` | Source/destination lot transfer line | `0 <= Received <= Shipped <= Requested`, destination lot required when `Received > 0` |

### Posting Procedure: `inventory.usp_PostPurchaseReceipt`

- Serializes concurrent posting attempts by locking the receipt header.
- Accepts only `Received` and `Inspected` receipts; returns `AlreadyPosted` idempotently when already `Posted`.
- Posts **`AcceptedQuantity` only** (rejected quantities never enter inventory).
- Creates/resolves `InventoryLot` and `InventoryBalance`, rejecting a reused lot number with a conflicting `ExpiryDate`.
- Inserts one `InventoryTransaction` (`MovementType = 'Receipt'`, positive `QuantityChange`) per positive accepted line, updates `InventoryBalance`, and sets receipt status to `Posted` atomically in a single transaction.

---

## 3. Reconciliation Logic (`inventory.vw_InventoryReconciliation`)

- Pre-aggregates `InventoryTransaction` by `InventoryLotID` **before** joining `InventoryBalance` via `FULL OUTER JOIN` to eliminate duplicate aggregation.
- Flags:
  - `IsMissingBalance = 1` when ledger transactions exist without a corresponding `InventoryBalance` row.
  - `IsMissingTransactions = 1` when a balance row exists with zero ledger rows.
  - `VarianceQuantity = OnHandQuantity - LedgerNetQuantity` (must be `0.000`).
  - `IsReconciled = 1` when balance row exists and `VarianceQuantity = 0`.
- **Assumptions:** `OnHandQuantity` starts at `0`, changes strictly via signed `InventoryTransaction.QuantityChange` entries, and `ReservedQuantity` is tracked on `InventoryBalance` only (not as a ledger movement).

---

## 4. Deployment Order & Commands

**Strict FK dependency order** (orchestrated by `003_inventory_schema_deploy.sql`):
1. `12_inventory_InventoryLot.sql`
2. `13_inventory_InventoryBalance.sql`
3. `15_inventory_StockAdjustment.sql`
4. `16_inventory_StockTransfer.sql`
5. `17_inventory_StockTransferLine.sql`
6. `14_inventory_InventoryTransaction.sql`
7. `003_inventory_PostPurchaseReceipt.sql`
8. `vw_InventoryReconciliation.sql`
9. `verify_inventory_schema.sql`

> Note: Deployment is **fail-fast (`:on error exit`) and idempotently rerunnable**, not single-transaction atomic across `GO` batches. Never deploy to `DE_FOOD_SOURCE` without explicit approval (`AllowLiveDeploy="YES"`).

Run from the repository root:

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveDeploy="NO" -i "01_Database\Source\Migrations\003_inventory_schema_deploy.sql"
```

Standalone read-only verification:

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -i "01_Database\Source\Migrations\verify_inventory_schema.sql"
```

---

## 5. Known Limitations

- Posting procedures for reservation, sales fulfilment, stock adjustment approval/posting, and inter-DC transfer dispatch/receipt are not yet implemented.
- `InventoryLot` uniqueness is scoped to `(ProductID, DistributionCentreID, LotNumber)` without `ExpiryDate`; conflicting expiry dates for a reused lot number are rejected by `usp_PostPurchaseReceipt`.
- `verify_inventory_schema.sql` checks existence of `inventory.usp_PostPurchaseReceipt` and `inventory.vw_InventoryReconciliation` (view column-contract diff can be added once deployed in Phase 5).
