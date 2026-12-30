# Inventory receipt posting procedure

Target: `DE_FOOD_SOURCE_DEV`
Procedure: `inventory.usp_PostPurchaseReceipt`

Run the SQL script in SSMS after the six inventory tables have been created.

Example:
```sql
USE DE_FOOD_SOURCE_DEV;
GO
EXEC inventory.usp_PostPurchaseReceipt @PurchaseReceiptID = 123;
GO
```

The procedure:
- serializes posting attempts by locking the receipt header;
- accepts only `Received` and `Inspected` receipts;
- posts `AcceptedQuantity` only;
- creates/identifies product-centre lots and balance rows;
- writes one ledger transaction per positive accepted receipt line;
- updates balances and sets the receipt to `Posted` in one transaction;
- returns `AlreadyPosted` for a receipt already posted.

Important review point:
`InventoryLot` currently has a unique key on (ProductID, DistributionCentreID, LotNumber), not expiry date. This procedure deliberately rejects a reused lot number with a different expiry date rather than silently changing lot identity.

This is the first posting procedure only. It does not yet implement reservation, sales fulfilment, stock adjustment approval/posting, or transfer dispatch/receipt.
