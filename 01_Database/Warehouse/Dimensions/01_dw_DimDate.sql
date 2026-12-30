/*
    Dimension DDL : [dw].[DimDate] (DE_FOOD_DW)
    Purpose       : Static conformed calendar dimension covering 2020-01-01 through 2030-12-31
                    (4,018 calendar days) plus sentinel members:
                      - 19000101 : Unknown
                      - 99991231 : Not Applicable
    Timezone Note : Dates represent calendar business days. When mapping UTC timestamps
                    (e.g., future FactInventoryDailySnapshot), convert to Asia/Colombo (UTC+05:30)
                    for business-day cutover while continuing to store raw UTC timestamps.
    Safety        : Non-destructive and idempotently seeded via IF NOT EXISTS.
*/

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'[dw].[DimDate]', N'U') IS NULL
BEGIN
    CREATE TABLE [dw].[DimDate]
    (
        [DateKey]        INT         NOT NULL,
        [FullDate]       DATE        NOT NULL,
        [CalendarYear]   SMALLINT    NOT NULL,
        [QuarterNumber]  TINYINT     NOT NULL,
        [QuarterName]    VARCHAR(10) NOT NULL,
        [MonthNumber]    TINYINT     NOT NULL,
        [MonthName]      VARCHAR(15) NOT NULL,
        [MonthShortName] CHAR(3)     NOT NULL,
        [YearMonth]      CHAR(7)     NOT NULL,
        [DayOfMonth]     TINYINT     NOT NULL,
        [DayOfYear]      SMALLINT    NOT NULL,
        [DayOfWeekNum]   TINYINT     NOT NULL,
        [DayName]        VARCHAR(15) NOT NULL,
        [WeekOfYear]     TINYINT     NOT NULL,
        [IsWeekend]      BIT         NOT NULL,
        [IsMonthEnd]     BIT         NOT NULL,
        [IsQuarterEnd]   BIT         NOT NULL,
        [IsYearEnd]      BIT         NOT NULL,
        [IsSentinel]     BIT         NOT NULL
            CONSTRAINT [DF_DimDate_IsSentinel] DEFAULT ((0)),

        CONSTRAINT [PK_DimDate] PRIMARY KEY CLUSTERED ([DateKey] ASC),
        CONSTRAINT [UQ_DimDate_FullDate] UNIQUE NONCLUSTERED ([FullDate] ASC),
        CONSTRAINT [CK_DimDate_QuarterNumber] CHECK ([QuarterNumber] BETWEEN (1) AND (4)),
        CONSTRAINT [CK_DimDate_MonthNumber] CHECK ([MonthNumber] BETWEEN (1) AND (12)),
        CONSTRAINT [CK_DimDate_DayOfMonth] CHECK ([DayOfMonth] BETWEEN (1) AND (31))
    );
END;
GO

/* Idempotent sentinel members */
IF NOT EXISTS (SELECT 1 FROM [dw].[DimDate] WHERE [DateKey] = 19000101)
BEGIN
    INSERT INTO [dw].[DimDate]
    (
        [DateKey], [FullDate], [CalendarYear], [QuarterNumber], [QuarterName],
        [MonthNumber], [MonthName], [MonthShortName], [YearMonth],
        [DayOfMonth], [DayOfYear], [DayOfWeekNum], [DayName], [WeekOfYear],
        [IsWeekend], [IsMonthEnd], [IsQuarterEnd], [IsYearEnd], [IsSentinel]
    )
    VALUES
        (19000101, '1900-01-01', 1900, 1, 'Unknown', 1, 'Unknown', 'UNK', '1900-01', 1, 1, 1, 'Unknown', 1, 0, 0, 0, 0, 1);
END;
GO

IF NOT EXISTS (SELECT 1 FROM [dw].[DimDate] WHERE [DateKey] = 99991231)
BEGIN
    INSERT INTO [dw].[DimDate]
    (
        [DateKey], [FullDate], [CalendarYear], [QuarterNumber], [QuarterName],
        [MonthNumber], [MonthName], [MonthShortName], [YearMonth],
        [DayOfMonth], [DayOfYear], [DayOfWeekNum], [DayName], [WeekOfYear],
        [IsWeekend], [IsMonthEnd], [IsQuarterEnd], [IsYearEnd], [IsSentinel]
    )
    VALUES
        (99991231, '9999-12-31', 9999, 4, 'N/A', 12, 'Not Applicable', 'N/A', '9999-12', 31, 365, 1, 'N/A', 52, 0, 1, 1, 1, 1);
END;
GO

/* Idempotent calendar generation: 2020-01-01 through 2030-12-31 (4,018 days) */
;WITH Nums AS (
    SELECT TOP (DATEDIFF(DAY, '2020-01-01', '2030-12-31') + 1)
           ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS n
    FROM sys.all_objects a
    CROSS JOIN sys.all_objects b
),
Dates AS (
    SELECT DATEADD(DAY, n, CAST('2020-01-01' AS DATE)) AS d
    FROM Nums
)
INSERT INTO [dw].[DimDate]
(
    [DateKey], [FullDate], [CalendarYear], [QuarterNumber], [QuarterName],
    [MonthNumber], [MonthName], [MonthShortName], [YearMonth],
    [DayOfMonth], [DayOfYear], [DayOfWeekNum], [DayName], [WeekOfYear],
    [IsWeekend], [IsMonthEnd], [IsQuarterEnd], [IsYearEnd], [IsSentinel]
)
SELECT
    YEAR(d) * 10000 + MONTH(d) * 100 + DAY(d),
    d,
    CAST(YEAR(d) AS SMALLINT),
    CAST(DATEPART(QUARTER, d) AS TINYINT),
    CONCAT('Q', DATEPART(QUARTER, d)),
    CAST(MONTH(d) AS TINYINT),
    DATENAME(MONTH, d),
    LEFT(DATENAME(MONTH, d), 3),
    CONVERT(CHAR(7), d, 120),
    CAST(DAY(d) AS TINYINT),
    CAST(DATEPART(DAYOFYEAR, d) AS SMALLINT),
    CAST(DATEPART(WEEKDAY, d) AS TINYINT),
    DATENAME(WEEKDAY, d),
    CAST(DATEPART(ISO_WEEK, d) AS TINYINT),
    CASE WHEN DATENAME(WEEKDAY, d) IN ('Saturday', 'Sunday') THEN 1 ELSE 0 END,
    CASE WHEN d = EOMONTH(d) THEN 1 ELSE 0 END,
    CASE WHEN d = EOMONTH(d) AND MONTH(d) IN (3, 6, 9, 12) THEN 1 ELSE 0 END,
    CASE WHEN MONTH(d) = 12 AND DAY(d) = 31 THEN 1 ELSE 0 END,
    0
FROM Dates
WHERE NOT EXISTS (
    SELECT 1 FROM [dw].[DimDate] dd
    WHERE dd.[DateKey] = YEAR(d) * 10000 + MONTH(d) * 100 + DAY(d)
);
GO
