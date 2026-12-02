# Timings: source_x4

Measured 2026-12-02 15:19.

## Environment
- PostgreSQL 16.16 (Debian 16.16-1.pgdg13+1) on x86_64-pc-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit
- clinical schema size: 300 MB
- effective_cache_size = 524288 8kB
- max_parallel_workers_per_gather = 2
- shared_buffers = 16384 8kB
- work_mem = 4096 kB

## Method
- Client-side timer: query sent -> last row received (psycopg, localhost).
- 1 cold run (see 'Cold' column) then 10 warm runs per query.
- p95 is nearest-rank: with 10 runs it equals the worst run.
- Plans: results/plans/source_x4/

## Results (seconds)
| Query | Rows | Cold | Cold means | Warm median | Warm p95 | Warm worst |
|---|---|---|---|---|---|---|
| q1_specialty_volume | 864 | 2.421 | restart+drop_caches | 1.791 | 2.315 | 2.315 |
| q2_diagnosis_procedure_pairs | 555 | 4.137 | restart+drop_caches | 3.338 | 3.552 | 3.552 |
| q3_readmission_rate | 12 | 2.141 | restart+drop_caches | 1.711 | 2.064 | 2.064 |
| q4_revenue | 312 | 0.927 | restart+drop_caches | 0.682 | 0.773 | 0.773 |
