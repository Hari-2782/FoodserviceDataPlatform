/*
    Integration Test Script : 006_logistics_workflow_tests.sql
    Target Database         : DE_FOOD_SOURCE_DEV ONLY (refuses DE_FOOD_SOURCE!)
    Safety                  : Uses isolated WF- prefixed rows and cleans up ONLY those rows
                              in strict FK order at the end (no TRUNCATE, no touching existing
                              fixtures). Verifies pre/post row counts match identically across
                              all 22 tables.
    Why not one outer TRAN  : usp_DispatchDelivery and usp_ConfirmDelivery execute real
                              BEGIN TRAN ... ROLLBACK TRAN on error (XACT_ABORT ON), so
                              running each test in its own transaction accurately validates
                              real atomic rollback behavior.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT OFF;
GO

IF DB_NAME() <> N'DE_FOOD_SOURCE_DEV'
    THROW 50060, 'SAFETY ABORT: 006_logistics_workflow_tests.sql must only run against DE_FOOD_SOURCE_DEV.', 1;

DECLARE @PreCounts TABLE (TableName VARCHAR(60), PreRows BIGINT);
INSERT INTO @PreCounts
SELECT s.name + '.' + t.name, (SELECT ISNULL(SUM(p.rows), 0) FROM sys.partitions p WHERE p.object_id = t.object_id AND p.index_id IN (0, 1))
FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id
WHERE s.name IN ('core', 'sales', 'procurement', 'inventory', 'logistics');

DECLARE @Failures INT = 0;
DECLARE @DC1 INT, @DC2 INT, @Sup INT, @Cat INT, @Cust BIGINT, @Prod1 INT, @Prod2 INT, @Car INT, @Veh INT;
DECLARE @Lot1 BIGINT, @LotRes BIGINT, @LotExp BIGINT, @LotDC2 BIGINT, @LotP2 BIGINT;
DECLARE @SO1 BIGINT, @SOL1 BIGINT, @SOL2 BIGINT;
DECLARE @D1 BIGINT, @DL1A BIGINT, @DL1B BIGINT, @DRes BIGINT, @DOvr BIGINT, @D2 BIGINT, @DL2A BIGINT;

BEGIN TRY
    /* Isolated WF-TEST master & inventory fixtures */
    INSERT INTO core.DistributionCentre (CentreCode, CentreName, City, Province) VALUES ('WF-DC1', 'WF DC 1', 'Colombo', 'Western');
    SET @DC1 = SCOPE_IDENTITY();
    INSERT INTO core.DistributionCentre (CentreCode, CentreName, City, Province) VALUES ('WF-DC2', 'WF DC 2', 'Kandy', 'Central');
    SET @DC2 = SCOPE_IDENTITY();
    INSERT INTO core.Supplier (SupplierCode, SupplierName) VALUES ('WF-SUP1', 'WF Supplier');
    SET @Sup = SCOPE_IDENTITY();
    INSERT INTO core.ProductCategory (CategoryCode, CategoryName) VALUES ('WF-CAT1', 'WF Cat');
    SET @Cat = SCOPE_IDENTITY();
    INSERT INTO core.Customer (CustomerCode, CustomerName, CustomerType, DistributionCentreID) VALUES ('WF-CUST1', 'WF Customer', 'Restaurant', @DC1);
    SET @Cust = SCOPE_IDENTITY();
    INSERT INTO core.Product (ProductCode, ProductName, ProductCategoryID, PrimarySupplierID, UnitOfMeasure, UnitCost, UnitPrice) VALUES ('WF-PRD1', 'WF Prod 1', @Cat, @Sup, 'KG', 100, 150);
    SET @Prod1 = SCOPE_IDENTITY();
    INSERT INTO core.Product (ProductCode, ProductName, ProductCategoryID, PrimarySupplierID, UnitOfMeasure, UnitCost, UnitPrice) VALUES ('WF-PRD2', 'WF Prod 2', @Cat, @Sup, 'KG', 50, 80);
    SET @Prod2 = SCOPE_IDENTITY();
    INSERT INTO logistics.Carrier (CarrierCode, CarrierName, CarrierType) VALUES ('WF-CAR1', 'WF Carrier', 'InternalFleet');
    SET @Car = SCOPE_IDENTITY();
    INSERT INTO logistics.Vehicle (VehicleCode, CarrierID, DistributionCentreID, VehicleType, MaxPayloadKg) VALUES ('WF-VEH1', @Car, @DC1, 'Refrigerated', 1000);
    SET @Veh = SCOPE_IDENTITY();

    -- Lots: Lot1 (Prod1, DC1, OnHand=20, Reserved=0), LotRes (Prod1, DC1, OnHand=10, Reserved=6),
    --       LotExp (Prod1, DC1, expired), LotDC2 (Prod1, DC2), LotP2 (Prod2, DC1)
    INSERT INTO inventory.InventoryLot (ProductID, DistributionCentreID, LotNumber, ExpiryDate) VALUES (@Prod1, @DC1, 'WF-LOT-1', '2028-12-31');
    SET @Lot1 = SCOPE_IDENTITY();
    INSERT INTO inventory.InventoryBalance (InventoryLotID, OnHandQuantity, ReservedQuantity) VALUES (@Lot1, 20, 0);
    INSERT INTO inventory.InventoryTransaction (InventoryLotID, MovementType, QuantityChange, SourceDocumentType, SourceDocumentID, PostingReference, OccurredAtUtc)
    VALUES (@Lot1, 'AdjustmentIncrease', 20, 'StockAdjustment', 99001, 'WF-INIT-1', SYSUTCDATETIME());

    INSERT INTO inventory.InventoryLot (ProductID, DistributionCentreID, LotNumber, ExpiryDate) VALUES (@Prod1, @DC1, 'WF-LOT-RES', '2028-12-31');
    SET @LotRes = SCOPE_IDENTITY();
    INSERT INTO inventory.InventoryBalance (InventoryLotID, OnHandQuantity, ReservedQuantity) VALUES (@LotRes, 10, 6);
    INSERT INTO inventory.InventoryTransaction (InventoryLotID, MovementType, QuantityChange, SourceDocumentType, SourceDocumentID, PostingReference, OccurredAtUtc)
    VALUES (@LotRes, 'AdjustmentIncrease', 10, 'StockAdjustment', 99002, 'WF-INIT-RES', SYSUTCDATETIME());

    INSERT INTO inventory.InventoryLot (ProductID, DistributionCentreID, LotNumber, ExpiryDate) VALUES (@Prod1, @DC1, 'WF-LOT-EXP', '2020-01-01');
    SET @LotExp = SCOPE_IDENTITY();
    INSERT INTO inventory.InventoryBalance (InventoryLotID, OnHandQuantity, ReservedQuantity) VALUES (@LotExp, 10, 0);

    INSERT INTO inventory.InventoryLot (ProductID, DistributionCentreID, LotNumber, ExpiryDate) VALUES (@Prod1, @DC2, 'WF-LOT-DC2', '2028-12-31');
    SET @LotDC2 = SCOPE_IDENTITY();
    INSERT INTO inventory.InventoryBalance (InventoryLotID, OnHandQuantity, ReservedQuantity) VALUES (@LotDC2, 10, 0);

    INSERT INTO inventory.InventoryLot (ProductID, DistributionCentreID, LotNumber, ExpiryDate) VALUES (@Prod2, @DC1, 'WF-LOT-P2', '2028-12-31');
    SET @LotP2 = SCOPE_IDENTITY();
    INSERT INTO inventory.InventoryBalance (InventoryLotID, OnHandQuantity, ReservedQuantity) VALUES (@LotP2, 10, 0);

    INSERT INTO sales.SalesOrder (SourceOrderID, OrderNumber, CustomerID, DistributionCentreID, OrderDate, RequiredDeliveryDate, OrderStatus)
    VALUES ('WF-SO1', 'WF-ORD-1', @Cust, @DC1, '2026-12-30', '2027-01-05', 'Confirmed');
    SET @SO1 = SCOPE_IDENTITY();
    INSERT INTO sales.SalesOrderLine (SalesOrderID, LineNumber, SourceOrderLineID, ProductID, OrderedQuantity, UnitPrice) VALUES (@SO1, 1, 'WF-SOL-1', @Prod1, 10, 150);
    SET @SOL1 = SCOPE_IDENTITY();
    INSERT INTO sales.SalesOrderLine (SalesOrderID, LineNumber, SourceOrderLineID, ProductID, OrderedQuantity, UnitPrice) VALUES (@SO1, 2, 'WF-SOL-2', @Prod1, 10, 150);
    SET @SOL2 = SCOPE_IDENTITY();

    -- T1: Dispatch happy path (two lines sharing @Lot1: 3 + 4 = 7)
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, CarrierID, VehicleID, PlannedDeliveryDate, DeliveryStatus)
    VALUES ('WF-D1', 'WF-DLV-1', @SO1, @Cust, @DC1, @Car, @Veh, '2027-01-02', 'Planned');
    SET @D1 = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, InventoryLotID, PlannedQuantity, DispatchedQuantity)
    VALUES (@D1, @SO1, @SOL1, 1, 'WF-DL-1A', @Lot1, 3, 3);
    SET @DL1A = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, InventoryLotID, PlannedQuantity, DispatchedQuantity)
    VALUES (@D1, @SO1, @SOL1, 2, 'WF-DL-1B', @Lot1, 4, 4);
    SET @DL1B = SCOPE_IDENTITY();

    EXEC logistics.usp_DispatchDelivery @DeliveryID = @D1, @DispatchedBy = N'wf_tester';

    IF (SELECT OnHandQuantity FROM inventory.InventoryBalance WHERE InventoryLotID = @Lot1) = 13
       AND (SELECT COUNT(*) FROM inventory.InventoryTransaction WHERE PostingReference IN (CONCAT('DLV:',@D1,':',@DL1A), CONCAT('DLV:',@D1,':',@DL1B))) = 2
       AND (SELECT DeliveryStatus FROM logistics.Delivery WHERE DeliveryID = @D1) = 'Dispatched'
       AND (SELECT COUNT(*) FROM logistics.DeliveryEvent WHERE DeliveryID = @D1 AND EventStatus = 'Dispatched') = 1
        PRINT 'PASS: T1 Dispatch happy path (multi-line same lot: 20 - 7 = 13, 2 ledger rows, 1 event)';
    ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T1 Dispatch happy path'; END;

    -- T2: Dispatch idempotent retry
    EXEC logistics.usp_DispatchDelivery @DeliveryID = @D1;
    IF (SELECT OnHandQuantity FROM inventory.InventoryBalance WHERE InventoryLotID = @Lot1) = 13
       AND (SELECT COUNT(*) FROM inventory.InventoryTransaction WHERE PostingReference LIKE CONCAT('DLV:',@D1,':%')) = 2
        PRINT 'PASS: T2 Dispatch idempotent retry (AlreadyDispatched, 0 extra ledger rows)';
    ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T2 Dispatch idempotent retry'; END;

    -- T3: Inventory reconciliation balanced
    IF EXISTS (SELECT 1 FROM inventory.vw_InventoryReconciliation WHERE InventoryLotID = @Lot1 AND OnHandQuantity = 13 AND LedgerNetQuantity = 13 AND VarianceQuantity = 0 AND IsReconciled = 1)
        PRINT 'PASS: T3 vw_InventoryReconciliation balanced (13.000 = 13.000)';
    ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T3 vw_InventoryReconciliation'; END;

    -- T4: ConfirmDelivery Delivered (no JSON, 0 inventory writes)
    DECLARE @TxnBefore INT = (SELECT COUNT(*) FROM inventory.InventoryTransaction);
    EXEC logistics.usp_ConfirmDelivery @DeliveryID = @D1, @OutcomeStatus = 'Delivered', @ProofOfDeliveryRef = 'POD-WF-1', @ReceivedByName = 'Chef A', @ConfirmedBy = N'wf_tester';
    IF (SELECT DeliveryStatus FROM logistics.Delivery WHERE DeliveryID = @D1) = 'Delivered'
       AND (SELECT COUNT(*) FROM inventory.InventoryTransaction) = @TxnBefore
       AND (SELECT DeliveredQuantity FROM logistics.DeliveryLine WHERE DeliveryLineID = @DL1A) = 3
        PRINT 'PASS: T4 ConfirmDelivery Delivered (0 inventory writes)';
    ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T4 ConfirmDelivery Delivered'; END;

    -- T5: ConfirmDelivery idempotent retry
    EXEC logistics.usp_ConfirmDelivery @DeliveryID = @D1, @OutcomeStatus = 'Delivered', @ProofOfDeliveryRef = 'POD-WF-1', @ReceivedByName = 'Chef A';
    IF (SELECT COUNT(*) FROM logistics.DeliveryEvent WHERE DeliveryID = @D1) = 2
        PRINT 'PASS: T5 ConfirmDelivery idempotent retry (AlreadyConfirmed, 0 extra events)';
    ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T5 ConfirmDelivery idempotent retry'; END;

    -- T6: Mismatch retry (52036)
    BEGIN TRY EXEC logistics.usp_ConfirmDelivery @DeliveryID = @D1, @OutcomeStatus = 'Delivered', @ProofOfDeliveryRef = 'POD-WRONG'; SET @Failures += 1; PRINT 'FAIL: T6'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52036 PRINT 'PASS: T6 ConfirmDelivery mismatch retry rejected (52036)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T6 err ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T7: Conflicting terminal outcome (52035)
    BEGIN TRY EXEC logistics.usp_ConfirmDelivery @DeliveryID = @D1, @OutcomeStatus = 'Failed', @FailureReason = 'Late test'; SET @Failures += 1; PRINT 'FAIL: T7'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52035 PRINT 'PASS: T7 Conflicting terminal outcome rejected (52035)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T7 err ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T8: Reserved inventory protected (OnHand=10, Reserved=6, Avail=4; request 5 -> 52015)
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, CarrierID, PlannedDeliveryDate)
    VALUES ('WF-D-RES', 'WF-DLV-RES', @SO1, @Cust, @DC1, @Car, '2027-01-02');
    SET @DRes = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, InventoryLotID, PlannedQuantity, DispatchedQuantity)
    VALUES (@DRes, @SO1, @SOL2, 1, 'WF-DL-RES', @LotRes, 5, 5);
    BEGIN TRY EXEC logistics.usp_DispatchDelivery @DeliveryID = @DRes; SET @Failures += 1; PRINT 'FAIL: T8'; END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() = 52015
           AND (SELECT ReservedQuantity FROM inventory.InventoryBalance WHERE InventoryLotID = @LotRes) = 6
           AND (SELECT OnHandQuantity FROM inventory.InventoryBalance WHERE InventoryLotID = @LotRes) = 10
           AND (SELECT DeliveryStatus FROM logistics.Delivery WHERE DeliveryID = @DRes) = 'Planned'
            PRINT 'PASS: T8 Reserved inventory protected & rolled back cleanly (52015)';
        ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T8 err ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END;
    END CATCH;

    -- T9: Over-dispatch across deliveries (@SOL1 has 7 of 10; request 4 -> 52012)
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, CarrierID, PlannedDeliveryDate)
    VALUES ('WF-D-OVR', 'WF-DLV-OVR', @SO1, @Cust, @DC1, @Car, '2027-01-02');
    SET @DOvr = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, InventoryLotID, PlannedQuantity, DispatchedQuantity)
    VALUES (@DOvr, @SO1, @SOL1, 1, 'WF-DL-OVR', @Lot1, 4, 4);
    BEGIN TRY EXEC logistics.usp_DispatchDelivery @DeliveryID = @DOvr; SET @Failures += 1; PRINT 'FAIL: T9'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52012 PRINT 'PASS: T9 Aggregate over-dispatch rejected (52012)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T9 err ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T10: Expired lot (52014)
    UPDATE logistics.DeliveryLine SET InventoryLotID = @LotExp, DispatchedQuantity = 1 WHERE DeliveryID = @DRes;
    BEGIN TRY EXEC logistics.usp_DispatchDelivery @DeliveryID = @DRes; SET @Failures += 1; PRINT 'FAIL: T10'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52014 PRINT 'PASS: T10 Expired lot rejected (52014)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T10 err ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T11: Wrong DC lot (52013)
    UPDATE logistics.DeliveryLine SET InventoryLotID = @LotDC2 WHERE DeliveryID = @DRes;
    BEGIN TRY EXEC logistics.usp_DispatchDelivery @DeliveryID = @DRes; SET @Failures += 1; PRINT 'FAIL: T11'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52013 PRINT 'PASS: T11 Wrong DC lot rejected (52013)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T11 err ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T12: Wrong Product lot (52013)
    UPDATE logistics.DeliveryLine SET InventoryLotID = @LotP2 WHERE DeliveryID = @DRes;
    BEGIN TRY EXEC logistics.usp_DispatchDelivery @DeliveryID = @DRes; SET @Failures += 1; PRINT 'FAIL: T12'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52013 PRINT 'PASS: T12 Wrong Product lot rejected (52013)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T12 err ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T13: Missing lot (52008)
    UPDATE logistics.DeliveryLine SET InventoryLotID = NULL WHERE DeliveryID = @DRes;
    BEGIN TRY EXEC logistics.usp_DispatchDelivery @DeliveryID = @DRes; SET @Failures += 1; PRINT 'FAIL: T13'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52008 PRINT 'PASS: T13 Missing lot rejected (52008)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T13 err ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T14: Missing carrier (52006)
    UPDATE logistics.Delivery SET CarrierID = NULL, VehicleID = NULL WHERE DeliveryID = @DRes;
    UPDATE logistics.DeliveryLine SET InventoryLotID = @Lot1 WHERE DeliveryID = @DRes;
    BEGIN TRY EXEC logistics.usp_DispatchDelivery @DeliveryID = @DRes; SET @Failures += 1; PRINT 'FAIL: T14'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52006 PRINT 'PASS: T14 Missing carrier rejected (52006)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T14 err ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- Reset undispatched test fixture line so it does not pollute @SOL2 reconciliation in T22
    UPDATE logistics.DeliveryLine SET DispatchedQuantity = 0 WHERE DeliveryID = @DRes;

    -- Dispatch D2 (on @SOL2, qty=5) then strict JSON & PartiallyDelivered/ReturnException tests
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, CarrierID, PlannedDeliveryDate)
    VALUES ('WF-D2', 'WF-DLV-2', @SO1, @Cust, @DC1, @Car, '2027-01-02');
    SET @D2 = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, InventoryLotID, PlannedQuantity, DispatchedQuantity)
    VALUES (@D2, @SO1, @SOL2, 1, 'WF-DL-2A', @Lot1, 5, 5);
    SET @DL2A = SCOPE_IDENTITY();
    EXEC logistics.usp_DispatchDelivery @DeliveryID = @D2;

    -- T15: Malformed JSON (52040)
    BEGIN TRY EXEC logistics.usp_ConfirmDelivery @D2, 'PartiallyDelivered', N'{bad json'; SET @Failures += 1; PRINT 'FAIL: T15'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52040 PRINT 'PASS: T15 Malformed JSON rejected (52040)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T15 ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T16: Non-array JSON (52041)
    BEGIN TRY EXEC logistics.usp_ConfirmDelivery @D2, 'PartiallyDelivered', N'{"DeliveryLineID":1}'; SET @Failures += 1; PRINT 'FAIL: T16'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52041 PRINT 'PASS: T16 Non-array JSON rejected (52041)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T16 ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T17: >3 decimal precision (52045)
    DECLARE @JPrec NVARCHAR(MAX) = CONCAT(N'[{"DeliveryLineID":',@DL2A,N',"DeliveredQuantity":1.2345,"ReturnedQuantity":0}]');
    BEGIN TRY EXEC logistics.usp_ConfirmDelivery @D2, 'PartiallyDelivered', @JPrec; SET @Failures += 1; PRINT 'FAIL: T17'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52045 PRINT 'PASS: T17 Over-precision 1.2345 rejected (52045)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T17 ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T18: Negative quantity (52045)
    DECLARE @JNeg NVARCHAR(MAX) = CONCAT(N'[{"DeliveryLineID":',@DL2A,N',"DeliveredQuantity":-1,"ReturnedQuantity":0}]');
    BEGIN TRY EXEC logistics.usp_ConfirmDelivery @D2, 'PartiallyDelivered', @JNeg; SET @Failures += 1; PRINT 'FAIL: T18'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52045 PRINT 'PASS: T18 Negative quantity rejected (52045)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T18 ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T19: Duplicate ID (52044)
    DECLARE @JDup NVARCHAR(MAX) = CONCAT(N'[{"DeliveryLineID":',@DL2A,N',"DeliveredQuantity":1,"ReturnedQuantity":0},{"DeliveryLineID":',@DL2A,N',"DeliveredQuantity":1,"ReturnedQuantity":0}]');
    BEGIN TRY EXEC logistics.usp_ConfirmDelivery @D2, 'PartiallyDelivered', @JDup; SET @Failures += 1; PRINT 'FAIL: T19'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52044 PRINT 'PASS: T19 Duplicate DeliveryLineID rejected (52044)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T19 ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T20: Foreign DeliveryLineID (52046)
    DECLARE @JFor NVARCHAR(MAX) = CONCAT(N'[{"DeliveryLineID":',@DL1A,N',"DeliveredQuantity":1,"ReturnedQuantity":0}]');
    BEGIN TRY EXEC logistics.usp_ConfirmDelivery @D2, 'PartiallyDelivered', @JFor; SET @Failures += 1; PRINT 'FAIL: T20'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52046 PRINT 'PASS: T20 Foreign DeliveryLineID rejected (52046)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T20 ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T21: Delivered + Returned > Dispatched (52048)
    DECLARE @JOvr NVARCHAR(MAX) = CONCAT(N'[{"DeliveryLineID":',@DL2A,N',"DeliveredQuantity":4,"ReturnedQuantity":2}]');
    BEGIN TRY EXEC logistics.usp_ConfirmDelivery @D2, 'PartiallyDelivered', @JOvr; SET @Failures += 1; PRINT 'FAIL: T21'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52048 PRINT 'PASS: T21 Sum > Dispatched rejected (52048)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T21 ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;

    -- T22: Valid PartiallyDelivered JSON (3 del, 0 ret -> 2 pending redelivery)
    DECLARE @JOk NVARCHAR(MAX) = CONCAT(N'[{"DeliveryLineID":',@DL2A,N',"DeliveredQuantity":3.000,"ReturnedQuantity":0,"LineExceptionReason":"Short 2"}]');
    EXEC logistics.usp_ConfirmDelivery @D2, 'PartiallyDelivered', @JOk, @ProofOfDeliveryRef = 'POD-WF-2';
    IF EXISTS (SELECT 1 FROM logistics.vw_DeliveryReconciliation WHERE SalesOrderLineID = @SOL2 AND DeliveredQty = 3 AND PendingRedeliveryQty = 2 AND FulfilmentStatus = 'PartiallyDelivered')
        PRINT 'PASS: T22 PartiallyDelivered confirmed & reconciled (Del=3, PendingRedel=2)';
    ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T22 PartiallyDelivered'; END;

    -- T23: Inconsistent previous dispatch ledger detection (52010)
    DELETE FROM inventory.InventoryTransaction WHERE PostingReference = CONCAT('DLV:',@D2,':',@DL2A);
    BEGIN TRY EXEC logistics.usp_DispatchDelivery @DeliveryID = @D2; SET @Failures += 1; PRINT 'FAIL: T23'; END TRY
    BEGIN CATCH IF ERROR_NUMBER() = 52010 PRINT 'PASS: T23 Inconsistent dispatch ledger detected (52010)'; ELSE BEGIN SET @Failures += 1; PRINT 'FAIL: T23 ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END; END CATCH;
END TRY
BEGIN CATCH
    SET @Failures += 1;
    PRINT 'UNEXPECTED ERROR: ' + CAST(ERROR_NUMBER() AS VARCHAR(10)) + ' - ' + ERROR_MESSAGE();
END CATCH;

/* Strict targeted cleanup of WF- rows only */
DELETE FROM logistics.DeliveryEvent WHERE DeliveryID IN (@D1, @DRes, @DOvr, @D2);
DELETE FROM logistics.DeliveryLine WHERE DeliveryID IN (@D1, @DRes, @DOvr, @D2);
DELETE FROM logistics.Delivery WHERE DeliveryID IN (@D1, @DRes, @DOvr, @D2);
DELETE FROM inventory.InventoryTransaction WHERE InventoryLotID IN (@Lot1, @LotRes, @LotExp, @LotDC2, @LotP2);
DELETE FROM inventory.InventoryBalance WHERE InventoryLotID IN (@Lot1, @LotRes, @LotExp, @LotDC2, @LotP2);
DELETE FROM inventory.InventoryLot WHERE InventoryLotID IN (@Lot1, @LotRes, @LotExp, @LotDC2, @LotP2);
DELETE FROM sales.SalesOrderLine WHERE SalesOrderID = @SO1;
DELETE FROM sales.SalesOrder WHERE SalesOrderID = @SO1;
DELETE FROM logistics.Vehicle WHERE VehicleID = @Veh;
DELETE FROM logistics.Carrier WHERE CarrierID = @Car;
DELETE FROM core.Product WHERE ProductID IN (@Prod1, @Prod2);
DELETE FROM core.Customer WHERE CustomerID = @Cust;
DELETE FROM core.ProductCategory WHERE ProductCategoryID = @Cat;
DELETE FROM core.Supplier WHERE SupplierID = @Sup;
DELETE FROM core.DistributionCentre WHERE DistributionCentreID IN (@DC1, @DC2);

DECLARE @PostDiff INT = (
    SELECT COUNT(*) FROM @PreCounts pre
    JOIN (
        SELECT s.name + '.' + t.name AS TableName, (SELECT ISNULL(SUM(p.rows), 0) FROM sys.partitions p WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS PostRows
        FROM sys.tables t JOIN sys.schemas s ON t.schema_id = s.schema_id
        WHERE s.name IN ('core', 'sales', 'procurement', 'inventory', 'logistics')
    ) post ON pre.TableName = post.TableName
    WHERE pre.PreRows <> post.PostRows
);

IF @PostDiff = 0 PRINT 'PASS: Cleanup verified — all 22 table row counts identical to pre-test baseline.';
ELSE BEGIN SET @Failures += @PostDiff; PRINT 'FAIL: Row count drift after cleanup!'; END;

IF @Failures > 0
BEGIN
    DECLARE @Msg NVARCHAR(400) = N'LOGISTICS WORKFLOW TESTS FAILED: ' + CAST(@Failures AS NVARCHAR(10)) + N' failure(s).';
    THROW 50062, @Msg, 1;
END;

PRINT '=== ALL 23 LOGISTICS WORKFLOW TESTS PASSED ===';
GO
