# Inventory schema table scripts

Target database: `DE_FOOD_SOURCE_DEV`
Branch: `feature/inventory-schema`

## Execution order

1. `12_inventory_InventoryLot.sql`
2. `13_inventory_InventoryBalance.sql`
3. `15_inventory_StockAdjustment.sql`
4. `16_inventory_StockTransfer.sql`
5. `17_inventory_StockTransferLine.sql`
6. `14_inventory_InventoryTransaction.sql`

Run each script in SSMS against `DE_FOOD_SOURCE_DEV`. These are table-layer scripts only. They do not yet implement posting procedures, deployment guards, permission hardening, or strict verification.

## Important implementation notes

- `InventoryLot` is scoped to product, distribution centre, and lot number.
- `InventoryBalance` is a current-state projection; available quantity is computed.
- `InventoryTransaction` uses signed quantities and a unique posting reference.
- `StockAdjustment` represents one lot-level adjustment per document.
- `StockTransferLine` supports partial shipment and receipt and records a destination lot.
- Receipt integration must create or resolve an inventory lot and balance row, then post accepted quantity through a transactionally controlled procedure.
- The table scripts are idempotent for initial creation, but they are not schema-drift repair scripts. Existing tables are not altered.
