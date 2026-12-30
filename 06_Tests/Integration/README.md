# Inventory integration test fixture

Run `004_inventory_test_fixture.sql` in SSMS against `DE_FOOD_SOURCE_DEV`.

The script is transaction-wrapped and re-runnable. It creates identifiable `TEST-` master and procurement records. It does not call the inventory posting procedure and does not create inventory balances or ledger movements.

Expected accepted quantity after posting:
- TEST-PROD-001: 8.000 KG
- TEST-PROD-002: 4.000 KG

Expected rejected quantity not posted:
- 2.000 KG total

After running, review the two result sets. Then execute the posting procedure using the returned `TestPurchaseReceiptID` only after confirming the receipt is `Received` and the line quantities are correct.
