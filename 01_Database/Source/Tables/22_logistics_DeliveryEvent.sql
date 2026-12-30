/*
    Table DDL    : [logistics].[DeliveryEvent]
    Deploy Order : 5 of 5 (depends on [logistics].[Delivery])
    Safety       : Non-destructive. Creates table and indexes only if they do not exist.
    Purpose      : Append-only status, PoD, and delivery-exception audit log.
    Security     : Append-only protection is enforced via permissions in the security phase
                   (not triggers):
                     - Application/ETL principals: DENY/no UPDATE or DELETE permissions.
                     - Event insertion: performed through controlled posting procedures.
                     - Administrative maintenance/archival: separately controlled.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[logistics].[DeliveryEvent]', N'U') IS NULL
BEGIN
    CREATE TABLE [logistics].[DeliveryEvent]
    (
        [DeliveryEventID] BIGINT IDENTITY(1,1) NOT NULL,
        [DeliveryID]      BIGINT               NOT NULL,
        [EventStatus]     VARCHAR(25)          NOT NULL,
        [OccurredAtUtc]   DATETIME2(3)         NOT NULL,
        [RecordedBy]      NVARCHAR(128)        NOT NULL
            CONSTRAINT [DF_DeliveryEvent_RecordedBy] DEFAULT (ORIGINAL_LOGIN()),
        [Notes]           VARCHAR(300)         NULL,
        [CreatedAtUtc]    DATETIME2(3)         NOT NULL
            CONSTRAINT [DF_DeliveryEvent_CreatedAtUtc] DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT [PK_DeliveryEvent]
            PRIMARY KEY CLUSTERED ([DeliveryEventID] ASC),

        CONSTRAINT [FK_DeliveryEvent_Delivery]
            FOREIGN KEY ([DeliveryID])
            REFERENCES [logistics].[Delivery] ([DeliveryID])
            ON DELETE NO ACTION
            ON UPDATE NO ACTION,

        CONSTRAINT [CK_DeliveryEvent_EventStatus]
            CHECK ([EventStatus] IN (
                'Planned', 'Picking', 'Dispatched', 'InTransit',
                'Delivered', 'PartiallyDelivered', 'Failed', 'Returned', 'Cancelled'
            ))
    );
END;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'[logistics].[DeliveryEvent]')
      AND name = N'IX_DeliveryEvent_Delivery_OccurredAt'
)
BEGIN
    CREATE NONCLUSTERED INDEX [IX_DeliveryEvent_Delivery_OccurredAt]
        ON [logistics].[DeliveryEvent] ([DeliveryID] ASC, [OccurredAtUtc] ASC);
END;
GO
