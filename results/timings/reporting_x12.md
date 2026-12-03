# Timings: reporting_x12

Measured 2026-12-03 08:22.

## Environment
- PostgreSQL 16.16 (Debian 16.16-1.pgdg13+1) on x86_64-pc-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit
- database: reporting, schema measured: rpt (924 MB)
- effective_cache_size = 524288 8kB
- max_parallel_workers_per_gather = 2
- shared_buffers = 16384 8kB
- work_mem = 4096 kB

## Method
- Client-side timer: query sent -> last row received (psycopg, localhost).
- 1 cold run (see 'Cold' column) then 10 warm runs per query.
- p95 is nearest-rank: with 10 runs it equals the worst run.
- Plans: results/plans/reporting_x12/

## Results (seconds)
| Query | Rows | Cold | Cold means | Warm median | Warm p95 | Warm worst |
|---|---|---|---|---|---|---|
| q1_specialty_volume | 864 | 0.0311 | restart+drop_caches | 0.0041 | 0.0150 | 0.0150 |
| q2_diagnosis_procedure_pairs | 300 | 0.0272 | restart+drop_caches | 0.0045 | 0.0070 | 0.0070 |
| q3_readmission_rate | 12 | 0.0306 | restart+drop_caches | 0.0042 | 0.0065 | 0.0065 |
| q4_revenue | 312 | 0.0180 | restart+drop_caches | 0.0045 | 0.0050 | 0.0050 |
