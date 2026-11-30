# Energy Usage Monitoring and Daily Aggregation

An Azure data pipeline that checks energy meter readings from 5 buildings, flags bad data and calculates daily energy use per building in kWh.

**Tools:** Azure Data Lake Storage Gen2, Azure Data Factory, Azure SQL Database, Power BI Desktop, Git.

## Folders

| Folder | Contents |
|---|---|
| 01_Problem_Statement | The project brief |
| 02_Input_Data | buildings.csv, meters.csv, meter_readings.csv |
| 03_SQL_Scripts | Tables, procedures, report views, analysis and acceptance queries (run in order 01 to 04) |
| 04_Data_Factory | Pipelines, validation data flow, datasets and linked services (JSON) |
| 05_Power_BI | Team6_Energy_Dashboard.pbix (3 pages) |
| 06_Output_Reports | Exception report and daily consumption, exported by the pipeline |
| 07_Documentation | Project report and screenshots |

## How it runs

1. The 3 CSV files are uploaded to the storage container `raw/energy`.
2. The Data Factory pipeline `pl_energy_load` copies them into Azure SQL.
3. The data flow `df_validate_meter_readings` sorts the readings, flags problems (duplicates, negative values, resets, gaps, unknown meters) and calculates consumption in kWh.
4. SQL views summarise the results, and the pipeline exports the exception report and daily consumption as CSV files.
5. The Power BI dashboard reads the SQL views.

## Result

Total consumption on 2026-06-01: **895.592 kWh**. BL02 used the most (459.309 kWh). BL05 has no meters. All 4 acceptance checks passed.
