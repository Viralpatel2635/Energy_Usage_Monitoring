/* =============================================================================
   Team 6 - Energy Usage Monitoring
   04_analysis_queries.sql : inspection, acceptance checks and analysis queries

   Run section by section in the Azure portal Query editor (or SSMS / VS Code)
   after the pipeline has loaded at least one file.
   ============================================================================= */

/* -----------------------------------------------------------------------------
   1. INSPECT THE RAW DATA (staging) - timestamps, meter identifiers, units
   ----------------------------------------------------------------------------- */

-- 1.1 Rows received per file and meter
SELECT source_file, meter_id, COUNT(*) AS rows_received
FROM stg.meter_reading_raw
GROUP BY source_file, meter_id
ORDER BY source_file, meter_id;

-- 1.2 Timestamp formats. Length 10 = date only (no time of day).
SELECT source_file,
       LEN(reading_timestamp)             AS timestamp_length,
       COUNT(*)                           AS rows_received,
       COUNT(DISTINCT reading_timestamp)  AS distinct_values,
       MIN(reading_timestamp)             AS example_value
FROM stg.meter_reading_raw
GROUP BY source_file, LEN(reading_timestamp)
ORDER BY source_file, timestamp_length;

-- 1.3 Rows sharing the same meter + timestamp. In the provided file every
--     meter's 12 readings share '2026-06-01', so the timestamp alone cannot
--     order them (and none of them are exact duplicates).
SELECT source_file, meter_id, reading_timestamp,
       COUNT(*)                           AS rows_with_this_timestamp,
       COUNT(DISTINCT cumulative_reading) AS distinct_readings
FROM stg.meter_reading_raw
GROUP BY source_file, meter_id, reading_timestamp
HAVING COUNT(*) > 1
ORDER BY source_file, meter_id;

-- 1.4 Meter identifiers in the readings that are not in meters.csv
SELECT DISTINCT r.source_file, r.meter_id
FROM stg.meter_reading_raw r
LEFT JOIN dw.dim_meter m ON m.meter_id = LTRIM(RTRIM(r.meter_id))
WHERE m.meter_id IS NULL;

-- 1.5 Measurement units per building (mixed Wh and kWh -> everything is converted to kWh)
SELECT b.building_id, b.building_name, b.building_type, m.unit,
       COUNT(m.meter_id)                  AS meters,
       STRING_AGG(m.meter_id, ', ')       AS meter_ids
FROM dw.dim_building b
LEFT JOIN dw.dim_meter m ON m.building_id = b.building_id
GROUP BY b.building_id, b.building_name, b.building_type, m.unit
ORDER BY b.building_id, m.unit;


/* -----------------------------------------------------------------------------
   2. ACCEPTANCE CRITERIA - every check should return PASS
   ----------------------------------------------------------------------------- */
SELECT 'Readings ordered by meter and timestamp before differences are calculated' AS acceptance_check,
       CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END AS result,
       COUNT(*) AS violations
FROM dw.meter_reading_validated
WHERE record_status = 'VALID' AND prev_reading_ts > reading_ts

UNION ALL
SELECT 'Negative interval consumption is flagged, not silently converted',
       CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END,
       COUNT(*)
FROM dw.meter_reading_validated
WHERE interval_consumption_raw < 0
  AND (interval_consumption_kwh IS NOT NULL
       OR interval_status NOT IN ('METER_RESET', 'READING_DECREASE'))

UNION ALL
SELECT 'Units are consistent within each meter',
       CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END,
       COUNT(*)
FROM (SELECT meter_id
      FROM dw.meter_reading_validated
      WHERE unit IS NOT NULL
      GROUP BY meter_id
      HAVING COUNT(DISTINCT unit) > 1) AS mixed_units

UNION ALL
SELECT 'Every raw row is validated exactly once',
       CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'FAIL' END,
       COUNT(*)
FROM (SELECT s.source_file
      FROM (SELECT source_file, COUNT(*) AS n FROM stg.meter_reading_raw GROUP BY source_file) s
      LEFT JOIN (SELECT source_file, COUNT(*) AS n FROM dw.meter_reading_validated GROUP BY source_file) v
             ON v.source_file = s.source_file
      WHERE v.n IS NULL OR v.n <> s.n) AS mismatched_files;


/* -----------------------------------------------------------------------------
   3. ANALYSIS
   ----------------------------------------------------------------------------- */

-- 3.1 What was loaded (compare rows_in_file with "rows read" in the ADF monitor)
SELECT * FROM rpt.vw_load_summary ORDER BY source_file;

-- 3.2 Daily consumption by building (kWh). NULL = building has no data, not zero.
SELECT source_file, consumption_date, building_id, building_name, building_type,
       meters_installed, meters_reporting, consumption_kwh, data_status
FROM rpt.vw_daily_building_consumption
ORDER BY source_file, consumption_date, consumption_kwh DESC;

-- 3.3 Building-wise totals and share of the site
SELECT source_file, building_id, building_name, building_type, consumption_kwh, share_of_site_pct
FROM rpt.vw_building_consumption
ORDER BY source_file, consumption_kwh DESC;

-- 3.4 Daily consumption by meter, in the meter's own unit and in kWh
SELECT source_file, consumption_date, building_id, meter_id, unit,
       consumption_meter_unit, consumption_kwh, excluded_intervals, gap_intervals
FROM rpt.vw_daily_meter_consumption
ORDER BY source_file, consumption_date, building_id, meter_id;

-- 3.5 Peak usage hour per building and for the whole site
SELECT source_file, consumption_date, building_id, building_name,
       peak_hour, peak_window, peak_consumption_kwh
FROM rpt.vw_peak_usage_hour
ORDER BY source_file, consumption_date, building_id;

-- 3.6 Hourly profile (input for the peak-hour chart)
SELECT source_file, consumption_date, building_id, interval_start_hour, interval_label,
       CAST(SUM(interval_consumption_kwh) AS DECIMAL(18,3)) AS consumption_kwh
FROM rpt.vw_interval_consumption
GROUP BY source_file, consumption_date, building_id, interval_start_hour, interval_label
ORDER BY source_file, consumption_date, building_id, interval_start_hour;

-- 3.7 Missing-reading counts per meter and day
SELECT source_file, reading_date, building_id, meter_id, expected_readings_per_day,
       rows_received, valid_readings, rejected_readings, missing_in_gaps, missing_vs_full_day
FROM rpt.vw_missing_reading_counts
ORDER BY source_file, reading_date, meter_id;

-- 3.8 Exception summary and full exception report
SELECT * FROM rpt.vw_exception_summary ORDER BY source_file, severity, exception_type;

SELECT * FROM rpt.vw_exception_report
ORDER BY source_file, CASE severity WHEN 'ERROR' THEN 1 WHEN 'WARNING' THEN 2 ELSE 3 END,
         exception_type, meter_id, file_line_number;

-- 3.9 Why unit conversion matters: the same totals if units were ignored.
--     Both BL03 meters report in Wh, so BL03 would look like ~494 "kWh".
--     Note: the Wh meters' raw values are as large as the kWh meters' values,
--     which may mean those meters are mislabelled - worth confirming.
SELECT d.source_file, d.building_id,
       SUM(d.consumption_meter_unit)                  AS sum_ignoring_units,
       CAST(SUM(d.consumption_kwh) AS DECIMAL(18,3))  AS sum_in_kwh
FROM rpt.vw_daily_meter_consumption d
GROUP BY d.source_file, d.building_id
ORDER BY d.source_file, d.building_id;
