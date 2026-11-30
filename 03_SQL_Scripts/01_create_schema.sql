/* =============================================================================
   Team 6 - Energy Usage Monitoring and Daily Aggregation
   01_create_schema.sql : schemas, tables, reference data, helper views

   Target : Azure SQL Database (also runs on SQL Server 2017+)
   Run    : once, before the first pipeline run. Re-runnable: it drops and
            recreates every project object (data is reloaded by the pipeline).

   Layers
     stg  raw landing    - readings exactly as received (all text) + row order
     dw   validated      - dimensions + every reading with its validation result
     rpt  reporting      - views used by Power BI and the CSV exports
     etl  procedures     - called by the Azure Data Factory pipeline
   ============================================================================= */

IF SCHEMA_ID('stg') IS NULL EXEC('CREATE SCHEMA stg');
IF SCHEMA_ID('dw')  IS NULL EXEC('CREATE SCHEMA dw');
IF SCHEMA_ID('rpt') IS NULL EXEC('CREATE SCHEMA rpt');
IF SCHEMA_ID('etl') IS NULL EXEC('CREATE SCHEMA etl');
GO

/* ---- Drop existing project views first (they depend on the tables) -------- */
DECLARE @drop NVARCHAR(MAX) = N'';
SELECT @drop += N'DROP VIEW ' + QUOTENAME(SCHEMA_NAME(schema_id)) + N'.' + QUOTENAME(name) + N';' + NCHAR(10)
FROM sys.views
WHERE SCHEMA_NAME(schema_id) IN ('stg', 'dw', 'rpt', 'etl');
EXEC sys.sp_executesql @drop;
GO

DROP TABLE IF EXISTS dw.meter_reading_validated;
DROP TABLE IF EXISTS stg.meter_reading_raw;
DROP TABLE IF EXISTS dw.dim_meter;
DROP TABLE IF EXISTS dw.dim_building;
DROP TABLE IF EXISTS dw.ref_unit_conversion;
GO

/* ---- Dimensions (loaded by ADF Copy activities from buildings.csv / meters.csv) */
CREATE TABLE dw.dim_building (
    building_id    VARCHAR(20)   NOT NULL CONSTRAINT PK_dim_building PRIMARY KEY,
    building_name  NVARCHAR(100) NOT NULL,
    building_type  NVARCHAR(50)  NOT NULL
);

-- One row per meter, so each meter has exactly one unit
-- ("units are consistent within each meter").
CREATE TABLE dw.dim_meter (
    meter_id     VARCHAR(20) NOT NULL CONSTRAINT PK_dim_meter PRIMARY KEY,
    building_id  VARCHAR(20) NOT NULL,
    unit         VARCHAR(10) NOT NULL
);

/* ---- Unit conversion reference: every reading is reported in kWh ---------- */
CREATE TABLE dw.ref_unit_conversion (
    unit           VARCHAR(10)   NOT NULL CONSTRAINT PK_ref_unit_conversion PRIMARY KEY,
    to_kwh_factor  DECIMAL(18,6) NOT NULL
);
INSERT INTO dw.ref_unit_conversion (unit, to_kwh_factor)
VALUES ('Wh', 0.001), ('kWh', 1), ('MWh', 1000);

/* ---- Raw landing table (ADF Copy activity: CSV -> here) --------------------
   source_row_id is an IDENTITY, so it records the order rows arrived in the
   file. All readings in the provided file share the same date-only timestamp,
   so this file order is the only way to sequence them. */
CREATE TABLE stg.meter_reading_raw (
    source_row_id       INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_stg_meter_reading_raw PRIMARY KEY,
    source_file         NVARCHAR(200) NOT NULL,
    meter_id            NVARCHAR(50)  NULL,
    reading_timestamp   NVARCHAR(50)  NULL,
    cumulative_reading  NVARCHAR(50)  NULL,
    loaded_at_utc       DATETIME2(0)  NOT NULL CONSTRAINT DF_stg_meter_reading_raw_loaded DEFAULT SYSUTCDATETIME()
);

/* ---- Validated readings (written by the ADF data flow) ---------------------
   Every source row lands here exactly once:
     record_status   = VALID or the reason the row was rejected
     interval_status = result of comparing a VALID reading with the previous
                       valid reading of the same meter                        */
CREATE TABLE dw.meter_reading_validated (
    source_file                NVARCHAR(200) NOT NULL,
    source_row_id              INT           NOT NULL,
    file_line_number           INT           NULL,  -- line in the CSV (header = line 1)
    meter_id                   VARCHAR(50)   NULL,
    building_id                VARCHAR(20)   NULL,
    unit                       VARCHAR(10)   NULL,
    reading_timestamp_raw      NVARCHAR(50)  NULL,  -- timestamp text as received
    reading_date               DATE          NULL,
    is_time_assumed            BIT           NULL,  -- 1 = file had a date but no time
    reading_seq                INT           NULL,  -- order of the reading within meter + day
    reading_ts                 DATETIME2(0)  NULL,  -- actual time, or assumed time (see is_time_assumed)
    cumulative_reading         DECIMAL(18,3) NULL,  -- in the meter's own unit
    prev_reading_ts            DATETIME2(0)  NULL,
    prev_cumulative_reading    DECIMAL(18,3) NULL,
    minutes_since_prev         INT           NULL,
    missing_readings_before    INT           NULL,  -- readings missing in the gap before this one
    interval_consumption_raw   DECIMAL(18,3) NULL,  -- current - previous, meter unit; negative kept for audit
    interval_consumption_kwh   DECIMAL(18,6) NULL,  -- NULL when the interval is not usable (reset/decrease)
    record_status              VARCHAR(30)   NOT NULL,
    interval_status            VARCHAR(30)   NULL,
    expected_interval_minutes  INT           NULL,  -- pipeline parameter used for this load
    loaded_at_utc              DATETIME2(0)  NOT NULL CONSTRAINT DF_meter_reading_validated_loaded DEFAULT SYSUTCDATETIME(),
    CONSTRAINT PK_meter_reading_validated PRIMARY KEY (source_file, source_row_id)
);
GO

/* ---- Helper views --------------------------------------------------------- */

-- Meter master data with its kWh conversion factor (NULL = unit not recognised).
CREATE VIEW dw.vw_meter
AS
SELECT  m.meter_id,
        m.building_id,
        m.unit,
        u.to_kwh_factor,
        CAST(CASE WHEN b.building_id IS NULL THEN 1 ELSE 0 END AS BIT) AS is_unknown_building
FROM dw.dim_meter m
LEFT JOIN dw.ref_unit_conversion u ON u.unit = m.unit
LEFT JOIN dw.dim_building        b ON b.building_id = m.building_id;
GO

-- Raw readings plus the CSV line number (the data flow and the fallback
-- procedure both read from here).
CREATE VIEW stg.vw_meter_reading_raw
AS
SELECT  source_row_id,
        source_file,
        CAST(ROW_NUMBER() OVER (PARTITION BY source_file ORDER BY source_row_id) + 1 AS INT) AS file_line_number,
        meter_id,
        reading_timestamp  AS reading_timestamp_text,
        cumulative_reading AS cumulative_reading_text
FROM stg.meter_reading_raw;
GO
