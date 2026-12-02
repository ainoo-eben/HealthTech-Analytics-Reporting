# Timings: source_x12

Measured 2026-12-02 21:13.

## Environment
- PostgreSQL 16.16 (Debian 16.16-1.pgdg13+1) on x86_64-pc-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit
- clinical schema size: 885 MB
- effective_cache_size = 524288 8kB
- max_parallel_workers_per_gather = 2
- shared_buffers = 16384 8kB
- work_mem = 4096 kB

## Method
- Client-side timer: query sent -> last row received (psycopg, localhost).
- 1 cold run (see 'Cold' column) then 10 warm runs per query.
- p95 is nearest-rank: with 10 runs it equals the worst run.
- Plans: results/plans/source_x12/

## Results (seconds)
| Query | Rows | Cold | Cold means | Warm median | Warm p95 | Warm worst |
|---|---|---|---|---|---|---|
| q1_specialty_volume | 864 | 3.145 | restart+drop_caches | 2.930 | 3.182 | 3.182 |
| q2_diagnosis_procedure_pairs | 555 | 11.870 | restart+drop_caches | 10.511 | 11.417 | 11.417 |
| q3_readmission_rate | 12 | 4.601 | restart+drop_caches | 4.201 | 4.900 | 4.900 |
| q4_revenue | 312 | 1.556 | restart+drop_caches | 1.281 | 2.205 | 2.205 |
