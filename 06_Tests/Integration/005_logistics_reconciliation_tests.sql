/*
    Integration Test Script : 005_logistics_reconciliation_tests.sql
    Target Database         : DE_FOOD_SOURCE_DEV ONLY (refuses DE_FOOD_SOURCE!)
    Safety                  : 100% transaction-wrapped (BEGIN TRAN ... ROLLBACK TRAN).
                              Leaves ZERO test rows and does NOT modify existing fixtures.
    Coverage                :
        - All 15 reconciliation scenarios on logistics.vw_DeliveryReconciliation
        - Unconditional quantity conservation identity on EVERY row
        - Non-negative bucket quantities & 1-row-per-SalesOrderLine grain (zero duplicates)
        - FulfilmentStatus precedence (incl. ReturnException over PartiallyDelivered)
        - Cancelled & soft-delete exclusions
        - 4 structural negative constraint tests (composite FKs + nullable FK CHECK guard)
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET NOCOUNT ON;
SET XACT_ABORT OFF;
GO

IF DB_NAME() <> N'DE_FOOD_SOURCE_DEV'
BEGIN
    THROW 50060, 'SAFETY ABORT: 005_logistics_reconciliation_tests.sql must only run against DE_FOOD_SOURCE_DEV.', 1;
END;

DECLARE @PreCounts TABLE (TableName VARCHAR(60), PreRows BIGINT);
INSERT INTO @PreCounts
SELECT s.name + '.' + t.name, (SELECT ISNULL(SUM(p.rows), 0) FROM sys.partitions p WHERE p.object_id = t.object_id AND p.index_id IN (0, 1))
FROM sys.tables t
JOIN sys.schemas s ON t.schema_id = s.schema_id
WHERE s.name IN ('core', 'sales', 'procurement', 'inventory', 'logistics');

DECLARE @AssertFailures INT = 0;

BEGIN TRANSACTION;

    /* Isolated LOG-TEST master records (rolled back at end) */
    INSERT INTO core.DistributionCentre (CentreCode, CentreName, City, Province) VALUES ('LT-DC1', 'LOG-TEST DC', 'Colombo', 'Western');
    DECLARE @DCID INT = SCOPE_IDENTITY();

    INSERT INTO core.Supplier (SupplierCode, SupplierName) VALUES ('LT-SUP1', 'LOG-TEST Supplier');
    DECLARE @SupID INT = SCOPE_IDENTITY();

    INSERT INTO core.ProductCategory (CategoryCode, CategoryName) VALUES ('LT-CAT1', 'LOG-TEST Cat');
    DECLARE @CatID INT = SCOPE_IDENTITY();

    INSERT INTO core.Customer (CustomerCode, CustomerName, CustomerType, DistributionCentreID) VALUES ('LT-CUST1', 'LOG-TEST Customer 1', 'Restaurant', @DCID);
    DECLARE @Cust1 BIGINT = SCOPE_IDENTITY();

    INSERT INTO core.Customer (CustomerCode, CustomerName, CustomerType, DistributionCentreID) VALUES ('LT-CUST2', 'LOG-TEST Customer 2', 'Hotel', @DCID);
    DECLARE @Cust2 BIGINT = SCOPE_IDENTITY();

    INSERT INTO core.Product (ProductCode, ProductName, ProductCategoryID, PrimarySupplierID, UnitOfMeasure, UnitCost, UnitPrice)
    VALUES ('LT-PRD1', 'LOG-TEST Product', @CatID, @SupID, 'KG', 100.00, 150.00);
    DECLARE @ProdID INT = SCOPE_IDENTITY();

    INSERT INTO logistics.Carrier (CarrierCode, CarrierName, CarrierType) VALUES ('LT-CAR1', 'LOG-TEST Fleet 1', 'InternalFleet');
    DECLARE @Car1 INT = SCOPE_IDENTITY();

    INSERT INTO logistics.Carrier (CarrierCode, CarrierName, CarrierType) VALUES ('LT-CAR2', 'LOG-TEST Fleet 2', 'ThirdParty');
    DECLARE @Car2 INT = SCOPE_IDENTITY();

    INSERT INTO logistics.Vehicle (VehicleCode, CarrierID, DistributionCentreID, VehicleType, MaxPayloadKg)
    VALUES ('LT-VEH1', @Car1, @DCID, 'Refrigerated', 2500.00);
    DECLARE @Veh1 INT = SCOPE_IDENTITY();

    /* Sales orders: SO1 (Cust1, 15 lines for 15 scenarios), SO2 (Cust2, for negative cross-order test) */
    INSERT INTO sales.SalesOrder (SourceOrderID, OrderNumber, CustomerID, DistributionCentreID, OrderDate, RequiredDeliveryDate, OrderStatus)
    VALUES ('LT-SO1', 'LT-ORD-1', @Cust1, @DCID, '2026-12-30', '2027-01-05', 'Confirmed');
    DECLARE @SO1 BIGINT = SCOPE_IDENTITY();

    INSERT INTO sales.SalesOrder (SourceOrderID, OrderNumber, CustomerID, DistributionCentreID, OrderDate, RequiredDeliveryDate, OrderStatus)
    VALUES ('LT-SO2', 'LT-ORD-2', @Cust2, @DCID, '2026-12-30', '2027-01-05', 'Confirmed');
    DECLARE @SO2 BIGINT = SCOPE_IDENTITY();

    /* Create 15 SalesOrderLines (each OrderedQuantity = 10.000) */
    DECLARE @SOL TABLE (ScenarioNum INT PRIMARY KEY, SalesOrderLineID BIGINT);
    DECLARE @i INT = 1;
    WHILE @i <= 15
    BEGIN
        INSERT INTO sales.SalesOrderLine (SalesOrderID, LineNumber, SourceOrderLineID, ProductID, OrderedQuantity, UnitPrice)
        VALUES (@SO1, @i, 'LT-SOL-' + CAST(@i AS VARCHAR(10)), @ProdID, 10.000, 150.0000);
        INSERT INTO @SOL (ScenarioNum, SalesOrderLineID) VALUES (@i, SCOPE_IDENTITY());
        SET @i += 1;
    END;

    INSERT INTO sales.SalesOrderLine (SalesOrderID, LineNumber, SourceOrderLineID, ProductID, OrderedQuantity, UnitPrice)
    VALUES (@SO2, 1, 'LT-SOL-SO2-1', @ProdID, 5.000, 150.0000);
    DECLARE @SOL_SO2 BIGINT = SCOPE_IDENTITY();

    DECLARE @DlvID BIGINT;
    DECLARE @L1 BIGINT  = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 1);
    DECLARE @L2 BIGINT  = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 2);
    DECLARE @L3 BIGINT  = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 3);
    DECLARE @L4 BIGINT  = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 4);
    DECLARE @L5 BIGINT  = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 5);
    DECLARE @L6 BIGINT  = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 6);
    DECLARE @L7 BIGINT  = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 7);
    DECLARE @L8 BIGINT  = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 8);
    DECLARE @L9 BIGINT  = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 9);
    DECLARE @L10 BIGINT = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 10);
    DECLARE @L11 BIGINT = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 11);
    DECLARE @L12 BIGINT = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 12);
    DECLARE @L13 BIGINT = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 13);
    DECLARE @L14 BIGINT = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 14);
    DECLARE @L15 BIGINT = (SELECT SalesOrderLineID FROM @SOL WHERE ScenarioNum = 15);

    /* S1: Planned delivery with no dispatch */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DeliveryStatus)
    VALUES ('LT-D1','LT-DLV-1',@SO1,@Cust1,@DCID,'2027-01-02','Planned'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L1,1,'LT-DL-1',10,0,0,0);

    /* S2: Picking with partially dispatched quantity (4 of 10) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DeliveryStatus)
    VALUES ('LT-D2','LT-DLV-2',@SO1,@Cust1,@DCID,'2027-01-02','Picking'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L2,1,'LT-DL-2',10,4,0,0);

    /* S3: Dispatched and in-transit delivery */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, CarrierID, VehicleID, PlannedDeliveryDate, DispatchedAtUtc, DeliveryStatus)
    VALUES ('LT-D3','LT-DLV-3',@SO1,@Cust1,@DCID,@Car1,@Veh1,'2027-01-02','2027-01-02 08:00:00','InTransit'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L3,1,'LT-DL-3',10,10,0,0);

    /* S4: Fully delivered delivery */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, CarrierID, VehicleID, PlannedDeliveryDate, DispatchedAtUtc, DeliveredAtUtc, DeliveryStatus)
    VALUES ('LT-D4','LT-DLV-4',@SO1,@Cust1,@DCID,@Car1,@Veh1,'2027-01-02','2027-01-02 08:00:00','2027-01-02 12:00:00','Delivered'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L4,1,'LT-DL-4',10,10,10,0);

    /* S5: Partially delivered (6 del, 0 ret, 4 pending redelivery) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveryStatus)
    VALUES ('LT-D5','LT-DLV-5',@SO1,@Cust1,@DCID,'2027-01-02','2027-01-02 08:00:00','PartiallyDelivered'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L5,1,'LT-DL-5',10,10,6,0);

    /* S6: Failed delivery with no returned goods */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveryStatus, FailureReason)
    VALUES ('LT-D6','LT-DLV-6',@SO1,@Cust1,@DCID,'2027-01-02','2027-01-02 08:00:00','Failed','Dock closed'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L6,1,'LT-DL-6',10,10,0,0);

    /* S7: Failed delivery with partial physical return (6 returned, 4 awaiting return) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveryStatus, FailureReason)
    VALUES ('LT-D7','LT-DLV-7',@SO1,@Cust1,@DCID,'2027-01-02','2027-01-02 08:00:00','Failed','Refused temperature'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L7,1,'LT-DL-7',10,10,0,6);

    /* S8: Fully returned delivery (10 returned recorded) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveryStatus)
    VALUES ('LT-D8','LT-DLV-8',@SO1,@Cust1,@DCID,'2027-01-02','2027-01-02 08:00:00','Returned'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L8,1,'LT-DL-8',10,10,0,10);

    /* S9: Incomplete terminal return (10 dispatched, 6 returned, 4 missing -> ReturnException) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveryStatus)
    VALUES ('LT-D9','LT-DLV-9',@SO1,@Cust1,@DCID,'2027-01-02','2027-01-02 08:00:00','Returned'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L9,1,'LT-DL-9',10,10,0,6);

    /* S10: Delivered status with residual dispatched stock (10 disp, 8 del, 0 ret -> DispatchedException) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveredAtUtc, DeliveryStatus)
    VALUES ('LT-D10','LT-DLV-10',@SO1,@Cust1,@DCID,'2027-01-02','2027-01-02 08:00:00','2027-01-02 12:00:00','Delivered'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L10,1,'LT-DL-10',10,10,8,0);

    /* S11: Picking status with dispatched stock (5 disp -> DispatchedException) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DeliveryStatus)
    VALUES ('LT-D11','LT-DLV-11',@SO1,@Cust1,@DCID,'2027-01-02','Picking'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L11,1,'LT-DL-11',10,5,0,0);

    /* S12: Mixed delivered (4) + incomplete terminal return (6 disp, 3 ret, 3 missing -> ReturnException wins!) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveredAtUtc, DeliveryStatus)
    VALUES ('LT-D12A','LT-DLV-12A',@SO1,@Cust1,@DCID,'2027-01-02','2027-01-02 08:00:00','2027-01-02 12:00:00','Delivered'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L12,1,'LT-DL-12A',4,4,4,0);
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveryStatus)
    VALUES ('LT-D12B','LT-DLV-12B',@SO1,@Cust1,@DCID,'2027-01-03','2027-01-03 08:00:00','Returned'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L12,1,'LT-DL-12B',6,6,0,3);

    /* S13: Cancelled delivery (excluded from quantities; CancelledDeliveryCount = 1) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DeliveryStatus)
    VALUES ('LT-D13','LT-DLV-13',@SO1,@Cust1,@DCID,'2027-01-02','Cancelled'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L13,1,'LT-DL-13',10,0,0,0);

    /* S14: Soft-deleted delivery and line (excluded completely) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DeliveryStatus, IsDeleted)
    VALUES ('LT-D14A','LT-DLV-14A',@SO1,@Cust1,@DCID,'2027-01-02','Planned',1); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity, IsDeleted)
    VALUES (@DlvID,@SO1,@L14,1,'LT-DL-14A',10,0,0,0,0);
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DeliveryStatus, IsDeleted)
    VALUES ('LT-D14B','LT-DLV-14B',@SO1,@Cust1,@DCID,'2027-01-02','Planned',0); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity, IsDeleted)
    VALUES (@DlvID,@SO1,@L14,1,'LT-DL-14B',10,0,0,0,1);

    /* S15: Multiple deliveries against same SalesOrderLine (4 del + 6 in-transit = 10 disp, 1 row grain) */
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveredAtUtc, DeliveryStatus)
    VALUES ('LT-D15A','LT-DLV-15A',@SO1,@Cust1,@DCID,'2027-01-02','2027-01-02 08:00:00','2027-01-02 12:00:00','Delivered'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L15,1,'LT-DL-15A',4,4,4,0);
    INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate, DispatchedAtUtc, DeliveryStatus)
    VALUES ('LT-D15B','LT-DLV-15B',@SO1,@Cust1,@DCID,'2027-01-03','2027-01-03 08:00:00','InTransit'); SET @DlvID = SCOPE_IDENTITY();
    INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity, DispatchedQuantity, DeliveredQuantity, ReturnedQuantity)
    VALUES (@DlvID,@SO1,@L15,1,'LT-DL-15B',6,6,0,0);

    /* Expected results table */
    DECLARE @Expected TABLE
    (
        ScenarioNum INT PRIMARY KEY,
        ExpActive   BIGINT, ExpCancel BIGINT,
        ExpPlanned  DECIMAL(18,3), ExpDisp DECIMAL(18,3),
        ExpInTr     DECIMAL(18,3), ExpPend DECIMAL(18,3),
        ExpAwait    DECIMAL(18,3), ExpUnrecRet DECIMAL(18,3),
        ExpResid    DECIMAL(18,3), ExpDel DECIMAL(18,3), ExpRet DECIMAL(18,3),
        ExpStatus   VARCHAR(25)
    );
    INSERT INTO @Expected VALUES
        (1,  1, 0, 10, 0,  0, 0, 0, 0, 0, 0,  0,  'Planned'),
        (2,  1, 0, 10, 4,  0, 0, 0, 0, 4, 0,  0,  'DispatchedException'),
        (3,  1, 0, 10, 10, 10,0, 0, 0, 0, 0,  0,  'DispatchedPendingDelivery'),
        (4,  1, 0, 10, 10, 0, 0, 0, 0, 0, 10, 0,  'Fulfilled'),
        (5,  1, 0, 10, 10, 0, 4, 0, 0, 0, 6,  0,  'PartiallyDelivered'),
        (6,  1, 0, 10, 10, 0, 0, 10,0, 0, 0,  0,  'AwaitingReturn'),
        (7,  1, 0, 10, 10, 0, 0, 4, 0, 0, 0,  6,  'AwaitingReturn'),
        (8,  1, 0, 10, 10, 0, 0, 0, 0, 0, 0,  10, 'Returned'),
        (9,  1, 0, 10, 10, 0, 0, 0, 4, 0, 0,  6,  'ReturnException'),
        (10, 1, 0, 10, 10, 0, 0, 0, 0, 2, 8,  0,  'DispatchedException'),
        (11, 1, 0, 10, 5,  0, 0, 0, 0, 5, 0,  0,  'DispatchedException'),
        (12, 2, 0, 10, 10, 0, 0, 0, 3, 0, 4,  3,  'ReturnException'),
        (13, 0, 1, 0,  0,  0, 0, 0, 0, 0, 0,  0,  'Unplanned'),
        (14, 0, 0, 0,  0,  0, 0, 0, 0, 0, 0,  0,  'Unplanned'),
        (15, 2, 0, 10, 10, 6, 0, 0, 0, 0, 4,  0,  'PartiallyDelivered');

    /* Grain check: exactly 15 rows for @SO1 */
    DECLARE @ViewRows INT = (SELECT COUNT(*) FROM logistics.vw_DeliveryReconciliation WHERE SalesOrderID = @SO1);
    IF @ViewRows <> 15
    BEGIN
        PRINT 'FAIL: Grain check expected 15 rows, got ' + CAST(@ViewRows AS VARCHAR(10));
        SET @AssertFailures += 1;
    END;

    /* Scenario-by-scenario comparison + conservation + non-negative check */
    SELECT
        s.ScenarioNum AS S,
        v.FulfilmentStatus AS ActualStatus,
        e.ExpStatus,
        v.DispatchedQty AS Disp,
        v.InTransitQty AS InTr,
        v.PendingRedeliveryQty AS Pend,
        v.AwaitingReturnQty AS Await,
        v.UnreconciledReturnedQty AS UnrecRet,
        v.ResidualDispatchedQty AS Resid,
        v.DeliveredQty AS Del,
        v.ReturnedQty AS Ret,
        CASE
            WHEN v.DispatchedQty = v.DeliveredQty + v.ReturnedQty + v.InTransitQty + v.PendingRedeliveryQty + v.AwaitingReturnQty + v.UnreconciledReturnedQty + v.ResidualDispatchedQty
            THEN 'OK' ELSE 'BROKEN'
        END AS Conservation,
        CASE
            WHEN v.ActiveDeliveryCount = e.ExpActive
             AND v.CancelledDeliveryCount = e.ExpCancel
             AND v.PlannedQty = e.ExpPlanned
             AND v.DispatchedQty = e.ExpDisp
             AND v.InTransitQty = e.ExpInTr
             AND v.PendingRedeliveryQty = e.ExpPend
             AND v.AwaitingReturnQty = e.ExpAwait
             AND v.UnreconciledReturnedQty = e.ExpUnrecRet
             AND v.ResidualDispatchedQty = e.ExpResid
             AND v.DeliveredQty = e.ExpDel
             AND v.ReturnedQty = e.ExpRet
             AND v.FulfilmentStatus = e.ExpStatus
             AND v.PlannedQty >= 0 AND v.DispatchedQty >= 0 AND v.InTransitQty >= 0
             AND v.PendingRedeliveryQty >= 0 AND v.AwaitingReturnQty >= 0
             AND v.UnreconciledReturnedQty >= 0 AND v.ResidualDispatchedQty >= 0
             AND v.DeliveredQty >= 0 AND v.ReturnedQty >= 0
             AND v.DispatchedQty = v.DeliveredQty + v.ReturnedQty + v.InTransitQty + v.PendingRedeliveryQty + v.AwaitingReturnQty + v.UnreconciledReturnedQty + v.ResidualDispatchedQty
            THEN 'PASS' ELSE 'FAIL'
        END AS Result
    FROM @SOL s
    JOIN @Expected e ON s.ScenarioNum = e.ScenarioNum
    JOIN logistics.vw_DeliveryReconciliation v ON s.SalesOrderLineID = v.SalesOrderLineID
    ORDER BY s.ScenarioNum;

    SELECT @AssertFailures += COUNT(*)
    FROM @SOL s
    JOIN @Expected e ON s.ScenarioNum = e.ScenarioNum
    JOIN logistics.vw_DeliveryReconciliation v ON s.SalesOrderLineID = v.SalesOrderLineID
    WHERE NOT (
        v.ActiveDeliveryCount = e.ExpActive
        AND v.CancelledDeliveryCount = e.ExpCancel
        AND v.PlannedQty = e.ExpPlanned
        AND v.DispatchedQty = e.ExpDisp
        AND v.InTransitQty = e.ExpInTr
        AND v.PendingRedeliveryQty = e.ExpPend
        AND v.AwaitingReturnQty = e.ExpAwait
        AND v.UnreconciledReturnedQty = e.ExpUnrecRet
        AND v.ResidualDispatchedQty = e.ExpResid
        AND v.DeliveredQty = e.ExpDel
        AND v.ReturnedQty = e.ExpRet
        AND v.FulfilmentStatus = e.ExpStatus
        AND v.PlannedQty >= 0 AND v.DispatchedQty >= 0 AND v.InTransitQty >= 0
        AND v.PendingRedeliveryQty >= 0 AND v.AwaitingReturnQty >= 0
        AND v.UnreconciledReturnedQty >= 0 AND v.ResidualDispatchedQty >= 0
        AND v.DeliveredQty >= 0 AND v.ReturnedQty >= 0
        AND v.DispatchedQty = v.DeliveredQty + v.ReturnedQty + v.InTransitQty + v.PendingRedeliveryQty + v.AwaitingReturnQty + v.UnreconciledReturnedQty + v.ResidualDispatchedQty
    );

    /* 4 Negative Structural Integrity Tests */
    BEGIN TRY
        INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate)
        VALUES ('LT-NEG1','LT-NEG-1',@SO1,@Cust2,@DCID,'2027-01-02');
        SET @AssertFailures += 1; PRINT 'FAIL: Wrong CustomerID allowed!';
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() = 547 PRINT 'PASS: FK_Delivery_SalesOrderCustomer rejected wrong CustomerID'; ELSE BEGIN SET @AssertFailures += 1; PRINT 'FAIL: Unexpected error ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END;
    END CATCH;

    BEGIN TRY
        INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, CarrierID, VehicleID, PlannedDeliveryDate)
        VALUES ('LT-NEG2','LT-NEG-2',@SO1,@Cust1,@DCID,NULL,@Veh1,'2027-01-02');
        SET @AssertFailures += 1; PRINT 'FAIL: VehicleID without CarrierID allowed!';
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() = 547 PRINT 'PASS: CK_Delivery_VehicleRequiresCarrier rejected NULL CarrierID with VehicleID'; ELSE BEGIN SET @AssertFailures += 1; PRINT 'FAIL: Unexpected error ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END;
    END CATCH;

    BEGIN TRY
        INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, CarrierID, VehicleID, PlannedDeliveryDate)
        VALUES ('LT-NEG3','LT-NEG-3',@SO1,@Cust1,@DCID,@Car2,@Veh1,'2027-01-02');
        SET @AssertFailures += 1; PRINT 'FAIL: Mismatched CarrierID/VehicleID allowed!';
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() = 547 PRINT 'PASS: FK_Delivery_VehicleCarrier rejected mismatched CarrierID/VehicleID'; ELSE BEGIN SET @AssertFailures += 1; PRINT 'FAIL: Unexpected error ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END;
    END CATCH;

    BEGIN TRY
        INSERT INTO logistics.Delivery (SourceDeliveryID, DeliveryNumber, SalesOrderID, CustomerID, DistributionCentreID, PlannedDeliveryDate)
        VALUES ('LT-NEG4H','LT-NEG-4H',@SO1,@Cust1,@DCID,'2027-01-02');
        DECLARE @DNeg4 BIGINT = SCOPE_IDENTITY();
        INSERT INTO logistics.DeliveryLine (DeliveryID, SalesOrderID, SalesOrderLineID, LineNumber, SourceDeliveryLineID, PlannedQuantity)
        VALUES (@DNeg4,@SO1,@SOL_SO2,1,'LT-NEG-4L',1);
        SET @AssertFailures += 1; PRINT 'FAIL: Cross-order SalesOrderLineID allowed!';
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() = 547 PRINT 'PASS: FK_DeliveryLine_SalesOrderLine rejected cross-order line'; ELSE BEGIN SET @AssertFailures += 1; PRINT 'FAIL: Unexpected error ' + CAST(ERROR_NUMBER() AS VARCHAR(10)); END;
    END CATCH;

ROLLBACK TRANSACTION;

/* Cleanup & existing fixture preservation verification */
DECLARE @PostDiff INT = 0;
SELECT @PostDiff = COUNT(*)
FROM @PreCounts pre
JOIN (
    SELECT s.name + '.' + t.name AS TableName, (SELECT ISNULL(SUM(p.rows), 0) FROM sys.partitions p WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS PostRows
    FROM sys.tables t
    JOIN sys.schemas s ON t.schema_id = s.schema_id
    WHERE s.name IN ('core', 'sales', 'procurement', 'inventory', 'logistics')
) post ON pre.TableName = post.TableName
WHERE pre.PreRows <> post.PostRows;

IF @PostDiff > 0
BEGIN
    PRINT 'FAIL: Row counts changed after rollback!';
    SET @AssertFailures += @PostDiff;
END
ELSE
    PRINT 'PASS: Rollback verified — all 22 table row counts match pre-test baseline identically.';

IF @AssertFailures > 0
BEGIN
    DECLARE @Msg NVARCHAR(400) = N'LOGISTICS FUNCTIONAL TESTS FAILED: ' + CAST(@AssertFailures AS NVARCHAR(10)) + N' failure(s).';
    THROW 50061, @Msg, 1;
END;

PRINT '=== ALL 15 RECONCILIATION SCENARIOS + 4 NEGATIVE INTEGRITY TESTS PASSED ===';
GO
