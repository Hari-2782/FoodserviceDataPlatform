# Verified Core Data Model (`DE_FOOD_SOURCE`)

- **Source of verification:** Live read-only metadata extraction from `localhost\DEPROJECT` (`DE_FOOD_SOURCE`)
- **SQL Server compatibility level:** `170` (SQL Server 2025)
- **Collation:** `SQL_Latin1_General_CP1_CI_AS`
- **Recovery model:** `FULL`
- **Row counts at baseline:** `0` across all 5 `core.*` tables

---

## 1. Environment & Database Status

| Database | State | Recovery Model | Compatibility | Collation |
|---|---|---|---|---|
| `DE_FOOD_CONTROL` | `ONLINE` | `FULL` | `170` | `SQL_Latin1_General_CP1_CI_AS` |
| `DE_FOOD_DW` | `ONLINE` | `FULL` | `170` | `SQL_Latin1_General_CP1_CI_AS` |
| `DE_FOOD_SOURCE` | `ONLINE` | `FULL` | `170` | `SQL_Latin1_General_CP1_CI_AS` |

**Schemas in `DE_FOOD_SOURCE`** (all owned by `dbo`):
`core`, `inventory`, `logistics`, `procurement`, `sales`, `staging`.

---

## 2. Entity Relationship Diagram

```mermaid
erDiagram
    DistributionCentre ||--o{ Customer : "serves (FK_Customer_DistributionCentre)"
    ProductCategory ||--o{ ProductCategory : "parent of (FK_ProductCategory_Parent)"
    ProductCategory ||--o{ Product : "classifies (FK_Product_Category)"
    Supplier ||--o{ Product : "primary supplier (FK_Product_Supplier)"

    DistributionCentre {
        int DistributionCentreID PK
        varchar(20) CentreCode UK
        varchar(150) CentreName
        varchar(100) City
        varchar(100) Province
        varchar(100) Country
        bit IsActive
        datetime2(0) CreatedAt
    }
    Customer {
        bigint CustomerID PK
        varchar(30) CustomerCode UK
        varchar(200) CustomerName
        varchar(30) CustomerType
        varchar(255) Email
        varchar(30) Phone
        varchar(100) City
        varchar(100) Province
        int DistributionCentreID FK
        bit IsActive
        datetime2(0) CreatedAt
    }
    Supplier {
        int SupplierID PK
        varchar(30) SupplierCode UK
        varchar(200) SupplierName
        varchar(255) ContactEmail
        varchar(30) Phone
        varchar(100) Country
        bit IsActive
        datetime2(0) CreatedAt
    }
    ProductCategory {
        int ProductCategoryID PK
        varchar(30) CategoryCode UK
        varchar(100) CategoryName
        int ParentCategoryID FK
        bit IsActive
    }
    Product {
        int ProductID PK
        varchar(30) ProductCode UK
        varchar(200) ProductName
        int ProductCategoryID FK
        int PrimarySupplierID FK
        varchar(20) UnitOfMeasure
        decimal(18_2) UnitCost
        decimal(18_2) UnitPrice
        bit IsPerishable
        bit IsActive
        datetime2(0) CreatedAt
    }
```

---

## 3. Deployment Order

To satisfy foreign-key dependencies in a clean database, deploy in this exact order (orchestrated by `01_Database/Source/Migrations/000_baseline_core_deploy.sql`):

| Order | Script | Dependencies |
|---|---|---|
| 0 | `00_create_schemas.sql` | None |
| 1 | `01_core_DistributionCentre.sql` | Schema `core` |
| 2 | `02_core_Supplier.sql` | Schema `core` |
| 3 | `03_core_ProductCategory.sql` | Schema `core` (self-referencing FK) |
| 4 | `04_core_Customer.sql` | `core.DistributionCentre` |
| 5 | `05_core_Product.sql` | `core.ProductCategory`, `core.Supplier` |

### Validation Database Policy & Reproducible Command

- **`DE_FOOD_SOURCE_DEV`** is the isolated validation database used for baseline deployment and schema-drift testing.
- **Do not deploy to the live `DE_FOOD_SOURCE` database as part of routine testing.** The deployment script enforces this safeguard by refusing execution on `DE_FOOD_SOURCE` unless `AllowLiveBaseline="YES"` is explicitly passed.

Run from the **repository root** (`D:\DataEngineering\FoodserviceDataPlatform`):

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -v ExpectedDatabase="DE_FOOD_SOURCE_DEV" SourceRoot="01_Database\Source" AllowLiveBaseline="NO" -i "01_Database\Source\Migrations\000_baseline_core_deploy.sql"
```

Run standalone read-only verification against any target database:

```powershell
sqlcmd -S "localhost\DEPROJECT" -E -C -d "DE_FOOD_SOURCE_DEV" -b -W -i "01_Database\Source\Migrations\verify_core_baseline.sql"
```

---

## 4. Data Dictionary

### 4.1 `core.DistributionCentre`

| # | Column | Type | Null | Identity | Default (Constraint Name) | Key |
|---:|---|---|:---:|---|---|---|
| 1 | `DistributionCentreID` | `int` | NO | `(1,1)` | — | PK (Clustered) |
| 2 | `CentreCode` | `varchar(20)` | NO | — | — | UQ (Nonclustered) |
| 3 | `CentreName` | `varchar(150)` | NO | — | — | — |
| 4 | `City` | `varchar(100)` | NO | — | — | — |
| 5 | `Province` | `varchar(100)` | NO | — | — | — |
| 6 | `Country` | `varchar(100)` | NO | — | `('Sri Lanka')` (`DF__Distribut__Count__4BAC3F29`) | — |
| 7 | `IsActive` | `bit` | NO | — | `((1))` (`DF__Distribut__IsAct__4CA06362`) | — |
| 8 | `CreatedAt` | `datetime2(0)` | NO | — | `(sysutcdatetime())` (`DF__Distribut__Creat__4D94879B`) | — |

### 4.2 `core.Supplier`

| # | Column | Type | Null | Identity | Default (Constraint Name) | Key |
|---:|---|---|:---:|---|---|---|
| 1 | `SupplierID` | `int` | NO | `(1,1)` | — | PK (Clustered) |
| 2 | `SupplierCode` | `varchar(30)` | NO | — | — | UQ (Nonclustered) |
| 3 | `SupplierName` | `varchar(200)` | NO | — | — | — |
| 4 | `ContactEmail` | `varchar(255)` | YES | — | — | — |
| 5 | `Phone` | `varchar(30)` | YES | — | — | — |
| 6 | `Country` | `varchar(100)` | YES | — | — | — |
| 7 | `IsActive` | `bit` | NO | — | `((1))` (`DF__Supplier__IsActi__5812160E`) | — |
| 8 | `CreatedAt` | `datetime2(0)` | NO | — | `(sysutcdatetime())` (`DF__Supplier__Create__59063A47`) | — |

### 4.3 `core.ProductCategory`

| # | Column | Type | Null | Identity | Default (Constraint Name) | Key |
|---:|---|---|:---:|---|---|---|
| 1 | `ProductCategoryID` | `int` | NO | `(1,1)` | — | PK (Clustered) |
| 2 | `CategoryCode` | `varchar(30)` | NO | — | — | UQ (Nonclustered) |
| 3 | `CategoryName` | `varchar(100)` | NO | — | — | — |
| 4 | `ParentCategoryID` | `int` | YES | — | — | FK → `core.ProductCategory.ProductCategoryID` |
| 5 | `IsActive` | `bit` | NO | — | `((1))` (`DF__ProductCa__IsAct__5CD6CB2B`) | — |

### 4.4 `core.Customer`

| # | Column | Type | Null | Identity | Default (Constraint Name) | Key |
|---:|---|---|:---:|---|---|---|
| 1 | `CustomerID` | `bigint` | NO | `(1,1)` | — | PK (Clustered) |
| 2 | `CustomerCode` | `varchar(30)` | NO | — | — | UQ (Nonclustered) |
| 3 | `CustomerName` | `varchar(200)` | NO | — | — | — |
| 4 | `CustomerType` | `varchar(30)` | NO | — | — | CHECK (`CK_Customer_Type`) |
| 5 | `Email` | `varchar(255)` | YES | — | — | — |
| 6 | `Phone` | `varchar(30)` | YES | — | — | — |
| 7 | `City` | `varchar(100)` | YES | — | — | — |
| 8 | `Province` | `varchar(100)` | YES | — | — | — |
| 9 | `DistributionCentreID` | `int` | NO | — | — | FK → `core.DistributionCentre.DistributionCentreID` |
| 10 | `IsActive` | `bit` | NO | — | `((1))` (`DF__Customer__IsActi__5165187F`) | — |
| 11 | `CreatedAt` | `datetime2(0)` | NO | — | `(sysutcdatetime())` (`DF__Customer__Create__52593CB8`) | — |

### 4.5 `core.Product`

| # | Column | Type | Null | Identity | Default (Constraint Name) | Key |
|---:|---|---|:---:|---|---|---|
| 1 | `ProductID` | `int` | NO | `(1,1)` | — | PK (Clustered) |
| 2 | `ProductCode` | `varchar(30)` | NO | — | — | UQ (Nonclustered) |
| 3 | `ProductName` | `varchar(200)` | NO | — | — | — |
| 4 | `ProductCategoryID` | `int` | NO | — | — | FK → `core.ProductCategory.ProductCategoryID` |
| 5 | `PrimarySupplierID` | `int` | NO | — | — | FK → `core.Supplier.SupplierID` |
| 6 | `UnitOfMeasure` | `varchar(20)` | NO | — | — | — |
| 7 | `UnitCost` | `decimal(18,2)` | NO | — | — | CHECK (`CK_Product_Cost`) |
| 8 | `UnitPrice` | `decimal(18,2)` | NO | — | — | CHECK (`CK_Product_Price`) |
| 9 | `IsPerishable` | `bit` | NO | — | `((0))` (`DF__Product__IsPeris__619B8048`) | — |
| 10 | `IsActive` | `bit` | NO | — | `((1))` (`DF__Product__IsActiv__628FA481`) | — |
| 11 | `CreatedAt` | `datetime2(0)` | NO | — | `(sysutcdatetime())` (`DF__Product__Created__6383C8BA`) | — |

---

## 5. Constraints & Indexes

### Primary Keys & Unique Constraints

| Table | Type | Constraint / Index Name | Key Column |
|---|---|---|---|
| `core.DistributionCentre` | `PRIMARY KEY CLUSTERED` | `PK__Distribu__769BD2A5514A286A` | `DistributionCentreID ASC` |
| `core.DistributionCentre` | `UNIQUE NONCLUSTERED` | `UQ__Distribu__9AD6D7595AE18A51` | `CentreCode ASC` |
| `core.Supplier` | `PRIMARY KEY CLUSTERED` | `PK__Supplier__4BE6669453C37BB9` | `SupplierID ASC` |
| `core.Supplier` | `UNIQUE NONCLUSTERED` | `UQ__Supplier__44BE981B160E41FB` | `SupplierCode ASC` |
| `core.ProductCategory` | `PRIMARY KEY CLUSTERED` | `PK__ProductC__3224ECEE320EAAAA` | `ProductCategoryID ASC` |
| `core.ProductCategory` | `UNIQUE NONCLUSTERED` | `UQ__ProductC__371BA95519DDF99C` | `CategoryCode ASC` |
| `core.Customer` | `PRIMARY KEY CLUSTERED` | `PK__Customer__A4AE64B841C6B836` | `CustomerID ASC` |
| `core.Customer` | `UNIQUE NONCLUSTERED` | `UQ__Customer__06678521D2898886` | `CustomerCode ASC` |
| `core.Product` | `PRIMARY KEY CLUSTERED` | `PK__Product__B40CC6EDCF15E8FE` | `ProductID ASC` |
| `core.Product` | `UNIQUE NONCLUSTERED` | `UQ__Product__2F4E024FCF25CDD4` | `ProductCode ASC` |

### Foreign Keys (all `NO_ACTION` / enabled / trusted)

| FK Name | Child | Parent | On Delete | On Update |
|---|---|---|---|---|
| `FK_Customer_DistributionCentre` | `core.Customer.DistributionCentreID` | `core.DistributionCentre.DistributionCentreID` | `NO_ACTION` | `NO_ACTION` |
| `FK_Product_Category` | `core.Product.ProductCategoryID` | `core.ProductCategory.ProductCategoryID` | `NO_ACTION` | `NO_ACTION` |
| `FK_Product_Supplier` | `core.Product.PrimarySupplierID` | `core.Supplier.SupplierID` | `NO_ACTION` | `NO_ACTION` |
| `FK_ProductCategory_Parent` | `core.ProductCategory.ParentCategoryID` | `core.ProductCategory.ProductCategoryID` | `NO_ACTION` | `NO_ACTION` |

### CHECK Constraints (all enabled / trusted)

| Table | Name | Definition |
|---|---|---|
| `core.Customer` | `CK_Customer_Type` | `([CustomerType]='Institution' OR [CustomerType]='Retail' OR [CustomerType]='Hotel' OR [CustomerType]='Restaurant')` |
| `core.Product` | `CK_Product_Cost` | `([UnitCost]>=(0))` |
| `core.Product` | `CK_Product_Price` | `([UnitPrice]>=(0))` |

---

## 6. Metadata Not Independently Verified

The read-only extraction inspected `sys.databases`, `sys.schemas`, `sys.tables`, `sys.partitions`, `sys.columns`, `sys.identity_columns`, `sys.computed_columns`, `sys.default_constraints`, `sys.indexes`, `sys.index_columns`, `sys.foreign_keys`, `sys.foreign_key_columns`, and `sys.check_constraints`. It did **not** inspect:

- Extended properties (`sys.extended_properties`)
- Triggers (`sys.triggers`)
- Synonyms (`sys.synonyms`)
- Database-level permissions, roles, or grants (`sys.database_permissions`)
- Filegroups, compression settings, or partitioning (`sys.filegroups`, `sys.partition_schemes`)
- Sequences (`sys.sequences`) or user-defined types

---

## 7. Design Observations for Future Phases

- **`CustomerID` is `BIGINT`** while `DistributionCentreID`, `SupplierID`, `ProductCategoryID`, and `ProductID` are `INT`. Ensure downstream FK columns (e.g., `sales.SalesOrder.CustomerID`) match `BIGINT`.
- **System-generated PK/UQ/DF names** are preserved verbatim in the baseline scripts for 1:1 parity with the live database. New tables (Phase 2+) should use explicit deterministic constraint names (`PK_<table>`, `UQ_<table>_<col>`, `DF_<table>_<col>`, `FK_<child>_<parent>`, `CK_<table>_<rule>`).
- **No `ModifiedAt` / `rowversion` column** currently exists on the 5 `core.*` tables, and `core.ProductCategory` has no `CreatedAt` column. Evaluate adding change-tracking timestamps before building incremental SCD Type 1/2 master-data ETL in Phase 5–6.
- **`Country` default on `DistributionCentre` is `'Sri Lanka'`** — note this for synthetic data generation in Phase 3 so generated provinces/cities are geographically consistent.
- **No nonclustered indexes on FK columns** exist yet on `core.Customer.DistributionCentreID`, `core.Product.ProductCategoryID`, `core.Product.PrimarySupplierID`, or `core.ProductCategory.ParentCategoryID`. Consider adding them only when justified by measured query plans.
