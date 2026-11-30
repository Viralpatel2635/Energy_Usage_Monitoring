/* =============================================================================
   Team 6 - Energy Usage Monitoring
   02_etl_procedures.sql : procedures called by the ADF pipeline

   etl.usp_prepare_load      Step 1 of every run. Clears earlier results for the
                             file being loaded, so re-running a file never
                             duplicates data.

   etl.usp_validate_readings Same rules as the data flow df_validate_meter_readings,
                             written in T-SQL. Used to (a) cross-check the data
                             flow output and (b) as a fallback: the pipeline can
                             call it with a Stored Procedure activity instead of
                             running the data flow.
   ============================================================================= */

CREATE OR ALTER PROCEDURE etl.usp_prepare_load
    @source_file NVARCHAR(200)
AS
BEGIN
    SET NOCOUNT ON;
    DELETE FROM dw.meter_reading_validated WHERE source_file = @source_file;
    DELETE FROM stg.meter_reading_raw       WHERE source_file = @source_file;
END;
GO

CREATE OR ALTER PROCEDURE etl.usp_validate_readings
    @source_file      NVARCHAR(200),
    @interval_minutes INT          = 120,   -- expected minutes between readings
    @reset_threshold  DECIMAL(5,4) = 0.10   -- drop to <= 10% of previous value = meter reset
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @interval_minutes IS NULL OR @interval_minutes <= 0
        THROW 50001, 'interval_minutes must be a positive number of minutes.', 1;

    BEGIN TRANSACTION;

    DELETE FROM dw.meter_reading_validated WHERE source_file = @source_file;

    WITH typed AS (          -- 1. trim and type the raw text
        SELECT  r.source_file,
                r.source_row_id,
                r.file_line_number,
                LTRIM(RTRIM(r.meter_id))                                          AS meter_id,
                LTRIM(RTRIM(r.reading_timestamp_text))                            AS reading_timestamp_raw,
                TRY_CONVERT(DECIMAL(18,3), LTRIM(RTRIM(r.cumulative_reading_text))) AS cumulative_reading,
                TRY_CONVERT(DATETIME2(0), LTRIM(RTRIM(r.reading_timestamp_text)))   AS ts_parsed,
                CASE WHEN r.reading_timestamp_text IS NULL THEN NULL
                     WHEN LEN(LTRIM(RTRIM(r.reading_timestamp_text))) <= 10 THEN 1
                     ELSE 0 END                                                   AS is_time_assumed
        FROM stg.vw_meter_reading_raw r
        WHERE r.source_file = @source_file
    ),
    with_meter AS (          -- 2. look up building, unit and kWh factor
        SELECT  t.*,
                m.meter_id AS m_meter_id,
                m.building_id,
                m.unit,
                m.to_kwh_factor
        FROM typed t
        LEFT JOIN dw.vw_meter m ON m.meter_id = t.meter_id
    ),
    ranked AS (              -- 3. exact duplicates: same meter, timestamp and reading
        SELECT  w.*,
                ROW_NUMBER() OVER (PARTITION BY w.meter_id, w.reading_timestamp_raw, w.cumulative_reading
                                   ORDER BY w.source_row_id) AS dup_rank
        FROM with_meter w
    ),
    classified AS (          -- 4. row-level checks, first failing rule wins
        SELECT  r.*,
                CAST(r.ts_parsed AS DATE) AS reading_date,
                CASE
                    WHEN r.ts_parsed IS NULL          THEN 'INVALID_TIMESTAMP'
                    WHEN r.cumulative_reading IS NULL THEN 'INVALID_READING'
                    WHEN r.cumulative_reading < 0     THEN 'NEGATIVE_READING'
                    WHEN r.m_meter_id IS NULL         THEN 'ORPHAN_METER'
                    WHEN r.to_kwh_factor IS NULL      THEN 'UNKNOWN_UNIT'
                    WHEN r.dup_rank > 1               THEN 'DUPLICATE_EXACT'
                    ELSE 'VALID'
                END AS record_status
        FROM ranked r
    ),
    sequenced AS (           -- 5. order valid readings by meter, timestamp, then file order
        SELECT  c.*,
                ROW_NUMBER() OVER (PARTITION BY c.meter_id, c.reading_date
                                   ORDER BY c.ts_parsed, c.source_row_id) AS reading_seq
        FROM classified c
        WHERE c.record_status = 'VALID'
    ),
    timed AS (               -- 6. date-only timestamps: assume one reading every @interval_minutes from 00:00
        SELECT  s.*,
                CASE WHEN s.is_time_assumed = 1
                     THEN DATEADD(MINUTE, (s.reading_seq - 1) * @interval_minutes, s.ts_parsed)
                     ELSE s.ts_parsed END AS reading_ts
        FROM sequenced s
    ),
    lagged AS (              -- 7. previous valid reading of the same meter
        SELECT  t.*,
                LAG(t.cumulative_reading) OVER (PARTITION BY t.meter_id ORDER BY t.reading_ts, t.source_row_id) AS prev_cumulative_reading,
                LAG(t.reading_ts)         OVER (PARTITION BY t.meter_id ORDER BY t.reading_ts, t.source_row_id) AS prev_reading_ts
        FROM timed t
    ),
    intervals AS (           -- 8. interval length, consumption and gaps
        SELECT  l.*,
                DATEDIFF(MINUTE, l.prev_reading_ts, l.reading_ts)  AS minutes_since_prev,
                l.cumulative_reading - l.prev_cumulative_reading   AS interval_consumption_raw,
                CASE WHEN l.prev_reading_ts IS NULL THEN 0
                     ELSE CASE WHEN ROUND(DATEDIFF(MINUTE, l.prev_reading_ts, l.reading_ts) * 1.0 / @interval_minutes, 0) - 1 > 0
                               THEN CAST(ROUND(DATEDIFF(MINUTE, l.prev_reading_ts, l.reading_ts) * 1.0 / @interval_minutes, 0) - 1 AS INT)
                               ELSE 0 END
                END AS missing_readings_before
        FROM lagged l
    )
    INSERT INTO dw.meter_reading_validated (
        source_file, source_row_id, file_line_number, meter_id, building_id, unit,
        reading_timestamp_raw, reading_date, is_time_assumed, reading_seq, reading_ts,
        cumulative_reading, prev_reading_ts, prev_cumulative_reading, minutes_since_prev,
        missing_readings_before, interval_consumption_raw, interval_consumption_kwh,
        record_status, interval_status, expected_interval_minutes)
    SELECT  i.source_file, i.source_row_id, i.file_line_number, i.meter_id, i.building_id, i.unit,
            i.reading_timestamp_raw, i.reading_date, i.is_time_assumed, i.reading_seq, i.reading_ts,
            i.cumulative_reading, i.prev_reading_ts, i.prev_cumulative_reading, i.minutes_since_prev,
            i.missing_readings_before,
            i.interval_consumption_raw,
            -- negative intervals are flagged below and never converted: consumption stays NULL
            CASE WHEN i.interval_consumption_raw >= 0
                 THEN CAST(i.interval_consumption_raw * i.to_kwh_factor AS DECIMAL(18,6)) END,
            i.record_status,
            CASE
                WHEN i.prev_cumulative_reading IS NULL THEN 'FIRST_READING'
                WHEN i.interval_consumption_raw < 0
                     AND i.cumulative_reading <= i.prev_cumulative_reading * @reset_threshold THEN 'METER_RESET'
                WHEN i.interval_consumption_raw < 0    THEN 'READING_DECREASE'
                WHEN i.minutes_since_prev = 0          THEN 'TIMESTAMP_CONFLICT'
                WHEN i.missing_readings_before > 0     THEN 'GAP'
                ELSE 'OK'
            END,
            @interval_minutes
    FROM intervals i
    UNION ALL
    SELECT  c.source_file, c.source_row_id, c.file_line_number, c.meter_id, c.building_id, c.unit,
            c.reading_timestamp_raw, c.reading_date, c.is_time_assumed, NULL, NULL,
            c.cumulative_reading, NULL, NULL, NULL,
            NULL, NULL, NULL,
            c.record_status, NULL,
            @interval_minutes
    FROM classified c
    WHERE c.record_status <> 'VALID';

    COMMIT TRANSACTION;
END;
GO
