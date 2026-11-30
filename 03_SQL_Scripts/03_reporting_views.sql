/* =============================================================================
   Team 6 - Energy Usage Monitoring
   03_reporting_views.sql : analytical views used by Power BI and the CSV exports

   rpt.vw_interval_consumption       one row per interval between two valid readings
   rpt.vw_daily_meter_consumption    daily kWh per meter
   rpt.vw_daily_building_consumption daily kWh per building (all buildings, even without meters)
   rpt.vw_building_consumption       building-wise totals and share of site consumption
   rpt.vw_peak_usage_hour            busiest hour per building and day (+ whole site)
   rpt.vw_missing_reading_counts     received / valid / rejected / missing readings per meter and day
   rpt.vw_exception_report           resets, decreases, gaps, duplicates and other data issues
   rpt.vw_exception_summary          exception counts by type
   rpt.vw_load_summary               one row per loaded file (reconciles with the ADF run)

   Consumption is always in kWh. An interval is attributed to the day and hour
   in which it starts.
   ============================================================================= */

CREATE OR ALTER VIEW rpt.vw_interval_consumption
AS
SELECT  v.source_file,
        v.meter_id,
        v.building_id,
        b.building_name,
        b.building_type,
        v.unit,
        CAST(v.prev_reading_ts AS DATE)                    AS consumption_date,
        v.prev_reading_ts                                  AS interval_start_ts,
        v.reading_ts                                       AS interval_end_ts,
        DATEPART(HOUR, v.prev_reading_ts)                  AS interval_start_hour,
        CONVERT(CHAR(5), v.prev_reading_ts, 108) + '-' + CONVERT(CHAR(5), v.reading_ts, 108) AS interval_label,
        v.minutes_since_prev                               AS interval_minutes,
        v.prev_cumulative_reading,
        v.cumulative_reading,
        v.interval_consumption_raw,                        -- meter unit, can be negative (flagged)
        v.interval_consumption_kwh,                        -- NULL when the interval is excluded
        v.interval_status,
        v.missing_readings_before,
        v.is_time_assumed
FROM dw.meter_reading_validated v
LEFT JOIN dw.dim_building b ON b.building_id = v.building_id
WHERE v.record_status = 'VALID'
  AND v.prev_reading_ts IS NOT NULL;
GO

CREATE OR ALTER VIEW rpt.vw_daily_meter_consumption
AS
SELECT  i.source_file,
        i.consumption_date,
        i.building_id,
        i.meter_id,
        i.unit,
        COUNT(*)                                                                                 AS intervals,
        SUM(CASE WHEN i.interval_status IN ('METER_RESET', 'READING_DECREASE') THEN 1 ELSE 0 END) AS excluded_intervals,
        SUM(CASE WHEN i.interval_status = 'GAP' THEN 1 ELSE 0 END)                               AS gap_intervals,
        SUM(CASE WHEN i.interval_consumption_raw >= 0 THEN i.interval_consumption_raw END)       AS consumption_meter_unit,
        CAST(SUM(i.interval_consumption_kwh) AS DECIMAL(18,6))                                   AS consumption_kwh,
        MIN(i.interval_start_ts)                                                                 AS first_reading_ts,
        MAX(i.interval_end_ts)                                                                   AS last_reading_ts
FROM rpt.vw_interval_consumption i
GROUP BY i.source_file, i.consumption_date, i.building_id, i.meter_id, i.unit;
GO

CREATE OR ALTER VIEW rpt.vw_daily_building_consumption
AS
WITH load_days AS (
    SELECT DISTINCT source_file, consumption_date
    FROM rpt.vw_interval_consumption
),
building_day AS (
    SELECT  source_file,
            consumption_date,
            building_id,
            COUNT(DISTINCT meter_id)                                                              AS meters_reporting,
            COUNT(*)                                                                              AS intervals,
            SUM(CASE WHEN interval_status IN ('METER_RESET', 'READING_DECREASE') THEN 1 ELSE 0 END) AS excluded_intervals,
            SUM(CASE WHEN interval_status = 'GAP' THEN 1 ELSE 0 END)                             AS gap_intervals,
            SUM(interval_consumption_kwh)                                                         AS consumption_kwh
    FROM rpt.vw_interval_consumption
    GROUP BY source_file, consumption_date, building_id
),
meters_installed AS (
    SELECT building_id, COUNT(*) AS meters_installed
    FROM dw.dim_meter
    GROUP BY building_id
)
SELECT  d.source_file,
        d.consumption_date,
        b.building_id,
        b.building_name,
        b.building_type,
        ISNULL(m.meters_installed, 0)              AS meters_installed,
        ISNULL(a.meters_reporting, 0)              AS meters_reporting,
        ISNULL(a.intervals, 0)                     AS intervals,
        ISNULL(a.excluded_intervals, 0)            AS excluded_intervals,
        ISNULL(a.gap_intervals, 0)                 AS gap_intervals,
        CAST(a.consumption_kwh AS DECIMAL(18,3))   AS consumption_kwh,   -- NULL = no data (not zero)
        CASE WHEN m.meters_installed IS NULL                    THEN 'NO METERS'
             WHEN a.building_id IS NULL                         THEN 'NO READINGS'
             WHEN a.excluded_intervals > 0 OR a.gap_intervals > 0 THEN 'CHECK EXCEPTIONS'
             ELSE 'OK' END                         AS data_status
FROM load_days d
CROSS JOIN dw.dim_building b
LEFT JOIN meters_installed m ON m.building_id = b.building_id
LEFT JOIN building_day a     ON a.source_file = d.source_file
                            AND a.consumption_date = d.consumption_date
                            AND a.building_id = b.building_id;
GO

CREATE OR ALTER VIEW rpt.vw_building_consumption
AS
SELECT  source_file,
        building_id,
        building_name,
        building_type,
        MAX(meters_installed)                          AS meters_installed,
        COUNT(consumption_kwh)                         AS days_with_data,
        CAST(SUM(consumption_kwh) AS DECIMAL(18,3))    AS consumption_kwh,
        CAST(AVG(consumption_kwh) AS DECIMAL(18,3))    AS avg_daily_kwh,
        CAST(100.0 * SUM(consumption_kwh)
             / NULLIF(SUM(SUM(consumption_kwh)) OVER (PARTITION BY source_file), 0) AS DECIMAL(6,2)) AS share_of_site_pct
FROM rpt.vw_daily_building_consumption
GROUP BY source_file, building_id, building_name, building_type;
GO

-- Peak usage hour: hour of day with the highest consumption. Only clean ('OK')
-- intervals are used, so a gap that spans several hours cannot win.
CREATE OR ALTER VIEW rpt.vw_peak_usage_hour
AS
WITH hourly AS (
    SELECT  source_file, consumption_date, building_id, building_name,
            interval_start_hour,
            CONVERT(CHAR(5), MIN(interval_start_ts), 108) + '-' + CONVERT(CHAR(5), MAX(interval_end_ts), 108) AS hour_window,
            SUM(interval_consumption_kwh) AS consumption_kwh,
            COUNT(DISTINCT meter_id)      AS meters
    FROM rpt.vw_interval_consumption
    WHERE interval_status = 'OK'
    GROUP BY source_file, consumption_date, building_id, building_name, interval_start_hour
    UNION ALL
    SELECT  source_file, consumption_date, 'ALL', 'All buildings',
            interval_start_hour,
            CONVERT(CHAR(5), MIN(interval_start_ts), 108) + '-' + CONVERT(CHAR(5), MAX(interval_end_ts), 108),
            SUM(interval_consumption_kwh),
            COUNT(DISTINCT meter_id)
    FROM rpt.vw_interval_consumption
    WHERE interval_status = 'OK'
    GROUP BY source_file, consumption_date, interval_start_hour
),
ranked AS (
    SELECT  h.*,
            ROW_NUMBER() OVER (PARTITION BY h.source_file, h.consumption_date, h.building_id
                               ORDER BY h.consumption_kwh DESC, h.interval_start_hour) AS rn
    FROM hourly h
)
SELECT  source_file,
        consumption_date,
        building_id,
        building_name,
        interval_start_hour                       AS peak_hour,
        hour_window                               AS peak_window,
        CAST(consumption_kwh AS DECIMAL(18,3))    AS peak_consumption_kwh,
        meters
FROM ranked
WHERE rn = 1;
GO

-- Missing-reading counts per meter and day. Every known meter is listed for
-- every day in the file, so a meter that sent nothing shows up as missing.
CREATE OR ALTER VIEW rpt.vw_missing_reading_counts
AS
WITH file_days AS (
    SELECT DISTINCT source_file, reading_date, expected_interval_minutes
    FROM dw.meter_reading_validated
    WHERE reading_date IS NOT NULL
),
meter_day AS (
    SELECT  source_file, meter_id, reading_date,
            COUNT(*)                                                   AS rows_received,
            SUM(CASE WHEN record_status = 'VALID' THEN 1 ELSE 0 END)   AS valid_readings,
            SUM(CASE WHEN record_status <> 'VALID' THEN 1 ELSE 0 END)  AS rejected_readings,
            SUM(ISNULL(missing_readings_before, 0))                    AS missing_in_gaps,
            MIN(CASE WHEN record_status = 'VALID' THEN reading_ts END) AS first_valid_reading_ts,
            MAX(CASE WHEN record_status = 'VALID' THEN reading_ts END) AS last_valid_reading_ts
    FROM dw.meter_reading_validated
    WHERE reading_date IS NOT NULL
    GROUP BY source_file, meter_id, reading_date
)
SELECT  f.source_file,
        f.reading_date,
        m.building_id,
        m.meter_id,
        f.expected_interval_minutes,
        1440 / f.expected_interval_minutes                     AS expected_readings_per_day,
        ISNULL(d.rows_received, 0)                             AS rows_received,
        ISNULL(d.valid_readings, 0)                            AS valid_readings,
        ISNULL(d.rejected_readings, 0)                         AS rejected_readings,
        ISNULL(d.missing_in_gaps, 0)                           AS missing_in_gaps,
        CASE WHEN 1440 / f.expected_interval_minutes - ISNULL(d.valid_readings, 0) > 0
             THEN 1440 / f.expected_interval_minutes - ISNULL(d.valid_readings, 0)
             ELSE 0 END                                        AS missing_vs_full_day,
        d.first_valid_reading_ts,
        d.last_valid_reading_ts
FROM file_days f
CROSS JOIN dw.dim_meter m
LEFT JOIN meter_day d ON d.source_file = f.source_file
                     AND d.reading_date = f.reading_date
                     AND d.meter_id = m.meter_id;
GO

CREATE OR ALTER VIEW rpt.vw_exception_report
AS
-- A. Rows rejected by row-level checks
SELECT  v.source_file,
        CAST('READING' AS VARCHAR(20))                                          AS exception_scope,
        CAST(CASE v.record_status WHEN 'DUPLICATE_EXACT' THEN 'WARNING' ELSE 'ERROR' END AS VARCHAR(10)) AS severity,
        CAST(v.record_status AS VARCHAR(40))                                    AS exception_type,
        v.building_id,
        v.meter_id,
        v.reading_date,
        v.file_line_number,
        v.reading_timestamp_raw,
        v.cumulative_reading,
        CAST(NULL AS DECIMAL(18,3))                                             AS prev_cumulative_reading,
        CAST(CASE v.record_status
                 WHEN 'DUPLICATE_EXACT'   THEN 'Same meter, timestamp and reading as an earlier row'
                 WHEN 'INVALID_READING'   THEN 'Reading is blank or not a number'
                 WHEN 'INVALID_TIMESTAMP' THEN 'Timestamp is blank or not a valid date/time'
                 WHEN 'NEGATIVE_READING'  THEN 'Cumulative reading is below zero'
                 WHEN 'ORPHAN_METER'      THEN 'Meter is not in meters.csv'
                 WHEN 'UNKNOWN_UNIT'      THEN 'Meter unit has no kWh conversion'
             END AS NVARCHAR(400))                                              AS details,
        CAST(CASE v.record_status
                 WHEN 'DUPLICATE_EXACT' THEN 'Later copy excluded; first copy kept'
                 ELSE 'Row excluded from all calculations'
             END AS NVARCHAR(200))                                              AS action_taken
FROM dw.meter_reading_validated v
WHERE v.record_status <> 'VALID'

UNION ALL
-- B. Problem intervals between two consecutive valid readings
SELECT  v.source_file,
        'INTERVAL',
        CASE v.interval_status WHEN 'READING_DECREASE' THEN 'ERROR' ELSE 'WARNING' END,
        v.interval_status,
        v.building_id,
        v.meter_id,
        v.reading_date,
        v.file_line_number,
        v.reading_timestamp_raw,
        v.cumulative_reading,
        v.prev_cumulative_reading,
        CASE v.interval_status
            WHEN 'METER_RESET'        THEN CONCAT('Reading dropped from ', FORMAT(v.prev_cumulative_reading, '0.###'), ' to ',
                                                  FORMAT(v.cumulative_reading, '0.###'), ' ', v.unit, ' - likely meter reset or rollover')
            WHEN 'READING_DECREASE'   THEN CONCAT('Reading decreased from ', FORMAT(v.prev_cumulative_reading, '0.###'), ' to ',
                                                  FORMAT(v.cumulative_reading, '0.###'), ' ', v.unit)
            WHEN 'GAP'                THEN CONCAT(v.missing_readings_before, ' reading(s) missing between ',
                                                  CONVERT(CHAR(16), v.prev_reading_ts, 120), ' and ', CONVERT(CHAR(16), v.reading_ts, 120))
            WHEN 'TIMESTAMP_CONFLICT' THEN 'Two different readings with the same timestamp'
        END,
        CASE v.interval_status
            WHEN 'METER_RESET'        THEN 'Interval consumption not counted (NULL); the next interval starts from the new value'
            WHEN 'READING_DECREASE'   THEN 'Interval consumption not counted (NULL); negative value kept in interval_consumption_raw'
            WHEN 'GAP'                THEN 'Consumption kept in the daily total; interval left out of peak-hour'
            WHEN 'TIMESTAMP_CONFLICT' THEN 'Kept in file order; interval left out of peak-hour'
        END
FROM dw.meter_reading_validated v
WHERE v.record_status = 'VALID'
  AND v.interval_status IN ('METER_RESET', 'READING_DECREASE', 'GAP', 'TIMESTAMP_CONFLICT')

UNION ALL
-- C. Date-only timestamps (one row per meter and day)
SELECT  v.source_file,
        'METER-DAY',
        'INFO',
        'TIMESTAMP_WITHOUT_TIME',
        v.building_id,
        v.meter_id,
        v.reading_date,
        MIN(v.file_line_number),
        MIN(v.reading_timestamp_raw),
        NULL,
        NULL,
        CONCAT(COUNT(*), ' readings share the date-only timestamp ', MIN(v.reading_timestamp_raw),
               '; ordered by file row, times assumed every ', MAX(v.expected_interval_minutes), ' minutes from 00:00'),
        'Readings kept; reading_ts is an assumption (is_time_assumed = 1)'
FROM dw.meter_reading_validated v
WHERE v.record_status = 'VALID'
  AND v.is_time_assumed = 1
GROUP BY v.source_file, v.building_id, v.meter_id, v.reading_date

UNION ALL
-- D. Master data checks, repeated for every loaded file so each file's report is complete
SELECT  f.source_file, 'MASTER DATA', 'INFO', 'BUILDING_WITHOUT_METERS',
        b.building_id, NULL, NULL, NULL, NULL, NULL, NULL,
        CONCAT(b.building_name, ' (', b.building_type, ') has no meters in meters.csv'),
        'Shown in reports with no consumption (blank, not zero)'
FROM (SELECT DISTINCT source_file FROM dw.meter_reading_validated) f
CROSS JOIN dw.dim_building b
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_meter m WHERE m.building_id = b.building_id)

UNION ALL
SELECT  f.source_file, 'MASTER DATA', 'ERROR', 'METER_UNKNOWN_BUILDING',
        m.building_id, m.meter_id, NULL, NULL, NULL, NULL, NULL,
        CONCAT('Meter ', m.meter_id, ' points to building ', m.building_id, ', which is not in buildings.csv'),
        'Readings validated but left out of building totals'
FROM (SELECT DISTINCT source_file FROM dw.meter_reading_validated) f
CROSS JOIN dw.vw_meter m
WHERE m.is_unknown_building = 1

UNION ALL
SELECT  f.source_file, 'MASTER DATA', 'ERROR', 'METER_UNKNOWN_UNIT',
        m.building_id, m.meter_id, NULL, NULL, NULL, NULL, NULL,
        CONCAT('Unit "', m.unit, '" has no kWh conversion in dw.ref_unit_conversion'),
        'Readings for this meter are rejected'
FROM (SELECT DISTINCT source_file FROM dw.meter_reading_validated) f
CROSS JOIN dw.vw_meter m
WHERE m.to_kwh_factor IS NULL;
GO

CREATE OR ALTER VIEW rpt.vw_exception_summary
AS
SELECT  source_file,
        exception_scope,
        severity,
        exception_type,
        COUNT(*) AS occurrences
FROM rpt.vw_exception_report
GROUP BY source_file, exception_scope, severity, exception_type;
GO

CREATE OR ALTER VIEW rpt.vw_load_summary
AS
SELECT  source_file,
        MAX(loaded_at_utc)                                                                   AS loaded_at_utc,
        MAX(expected_interval_minutes)                                                       AS expected_interval_minutes,
        MIN(reading_date)                                                                    AS first_date,
        MAX(reading_date)                                                                    AS last_date,
        COUNT(*)                                                                             AS rows_in_file,
        SUM(CASE WHEN record_status = 'VALID' THEN 1 ELSE 0 END)                             AS valid_readings,
        SUM(CASE WHEN record_status <> 'VALID' THEN 1 ELSE 0 END)                            AS rejected_readings,
        COUNT(DISTINCT CASE WHEN record_status = 'VALID' THEN meter_id END)                  AS meters_with_valid_readings,
        SUM(CASE WHEN record_status = 'VALID' AND prev_reading_ts IS NOT NULL THEN 1 ELSE 0 END) AS intervals,
        SUM(CASE WHEN interval_status IN ('METER_RESET', 'READING_DECREASE') THEN 1 ELSE 0 END) AS excluded_intervals,
        SUM(ISNULL(missing_readings_before, 0))                                              AS missing_in_gaps,
        CAST(SUM(interval_consumption_kwh) AS DECIMAL(18,3))                                 AS total_consumption_kwh
FROM dw.meter_reading_validated
GROUP BY source_file;
GO
