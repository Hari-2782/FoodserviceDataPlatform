"""Idempotent DimDate sentinel verification and calendar range population."""

from __future__ import annotations

from datetime import date
import pyodbc
from pydantic import BaseModel

from ..db import drain_cursor
from ..exceptions import FatalDbError

UNKNOWN_DATE_KEY = 19000101
NA_DATE_KEY = 99991231


class DimDateResult(BaseModel):
    sentinels_present: int
    calendar_rows_inserted: int
    total_rows: int


def ensure_dim_date(
    dw_conn: pyodbc.Connection,
    *,
    start_date: date = date(2020, 1, 1),
    end_date: date = date(2030, 12, 31),
    commit: bool = True,
) -> DimDateResult:
    """Idempotently ensure DimDate sentinels (19000101, 99991231) and calendar range exist."""
    if end_date < start_date:
        raise ValueError("end_date must be >= start_date.")

    cur = dw_conn.cursor()
    try:
        cur.execute(
            """
            SET NOCOUNT ON;
            IF NOT EXISTS (SELECT 1 FROM [dw].[DimDate] WHERE [DateKey] = 19000101)
                INSERT INTO [dw].[DimDate]
                (
                    [DateKey], [FullDate], [CalendarYear], [QuarterNumber], [QuarterName],
                    [MonthNumber], [MonthName], [MonthShortName], [YearMonth],
                    [DayOfMonth], [DayOfYear], [DayOfWeekNum], [DayName], [WeekOfYear],
                    [IsWeekend], [IsMonthEnd], [IsQuarterEnd], [IsYearEnd], [IsSentinel]
                )
                VALUES
                    (19000101, '1900-01-01', 1900, 1, 'Unknown', 1, 'Unknown', 'UNK', '1900-01', 1, 1, 1, 'Unknown', 1, 0, 0, 0, 0, 1);

            IF NOT EXISTS (SELECT 1 FROM [dw].[DimDate] WHERE [DateKey] = 99991231)
                INSERT INTO [dw].[DimDate]
                (
                    [DateKey], [FullDate], [CalendarYear], [QuarterNumber], [QuarterName],
                    [MonthNumber], [MonthName], [MonthShortName], [YearMonth],
                    [DayOfMonth], [DayOfYear], [DayOfWeekNum], [DayName], [WeekOfYear],
                    [IsWeekend], [IsMonthEnd], [IsQuarterEnd], [IsYearEnd], [IsSentinel]
                )
                VALUES
                    (99991231, '9999-12-31', 9999, 4, 'N/A', 12, 'Not Applicable', 'N/A', '9999-12', 31, 365, 1, 'N/A', 52, 0, 1, 1, 1, 1);

            ;WITH Nums AS (
                SELECT TOP (DATEDIFF(DAY, ?, ?) + 1)
                       ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS n
                FROM sys.all_objects a
                CROSS JOIN sys.all_objects b
            ),
            Dates AS (
                SELECT DATEADD(DAY, n, CAST(? AS DATE)) AS d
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

            DECLARE @Inserted INT = @@ROWCOUNT;
            SELECT
                (SELECT COUNT(*) FROM [dw].[DimDate] WHERE [DateKey] IN (19000101, 99991231) AND [IsSentinel] = 1) AS SentinelsPresent,
                @Inserted AS CalendarInserted,
                (SELECT COUNT(*) FROM [dw].[DimDate]) AS TotalRows;
            """,
            start_date,
            end_date,
            start_date,
        )
        row = cur.fetchone()
        drain_cursor(cur)
        if commit:
            dw_conn.commit()
    except Exception:
        if commit:
            try:
                dw_conn.rollback()
            except Exception:
                pass
        raise
    finally:
        try:
            cur.close()
        except Exception:
            pass

    if row is None or int(row[0]) != 2:
        raise FatalDbError("DimDate sentinel verification failed (expected 19000101 and 99991231).")

    return DimDateResult(
        sentinels_present=int(row[0]),
        calendar_rows_inserted=int(row[1]),
        total_rows=int(row[2]),
    )
