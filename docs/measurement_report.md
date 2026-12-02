# Query latency report: Q1–Q4

**Status:** "Before" half complete: the four questions measured against the clinical schema as it is today. The "after" half is added once the reporting layer exists, measured the same way.

## Target

**Each of Q1–Q4 answers in under 1 second (warm median), at today's size and at three times that size.**

This is an assumption, not a figure from the client. The brief asks for Q1 "instantly" and for all four to be "fast enough to pull up mid-meeting". One second is the usual threshold below which a person does not feel they are waiting. To be confirmed with the client.

## Method

**Environment** (deliberately modest and fixed, so before and after are comparable):

| Item | Value |
|---|---|
| Host | Windows 11, Docker Desktop (Linux VM, 8 CPUs / 16 GB visible to Docker) |
| Database container | PostgreSQL 16.16, capped at **2 CPUs and 2 GB RAM**, `shm_size` 256 MB |
| Postgres settings | Defaults, untouched: `shared_buffers` 128 MB, `work_mem` 4 MB, `effective_cache_size` 4 GB, up to 2 parallel workers per query |
| Data | Client's `schema.sql` and `load.sql`, unchanged, loaded from the scaled extract (see [ADR-001](../decisions/ADR-001-scale-up-method.md)) |

| Scale | Encounters | Diagnoses | Procedures | Bills | Clinical schema size |
|---|---|---|---|---|---|
| ×4 (default, ≈ today's size) | 554,752 | 1,022,448 | 505,508 | 546,448 | 300 MB |
| ×12 (3× the default) | 1,664,256 | 3,067,344 | 1,516,524 | 1,639,344 | 885 MB |

**What was timed:** from the moment the query is sent to the moment the **last row** is received by the client (Python `psycopg` over localhost). This is what a person waiting for the answer experiences. The queries are the four files in `sql/source/`, run as they are.

**Runs per query, per scale:**

1. **One cold run:** Postgres restarted (empties its own cache) and the Linux VM's file cache dropped (so data is read from disk). Every run confirmed both steps succeeded.
2. **Ten warm runs** straight after, with data in memory.
3. **One `EXPLAIN (ANALYZE, BUFFERS)`** run, saved to `results/plans/<scale>/`, used to explain the times, not as the timing itself.

Fresh table statistics (`ANALYZE`) were taken before each benchmark, as autovacuum keeps them in production.

**Figure reported:** the **warm median** is the headline. Cold, p95 and worst are shown beside it. p95 uses the nearest-rank method, so with ten runs it equals the worst run.

**How to reproduce:**

```powershell
.\.venv\Scripts\python scripts\scale_up.py --factor 4        # or 12
docker compose exec -w /workspace/data/scaled/x4 db psql -U healthtech -d healthtech -v ON_ERROR_STOP=1 -f /workspace/schema.sql
docker compose exec -w /workspace/data/scaled/x4 db psql -U healthtech -d healthtech -v ON_ERROR_STOP=1 -f /workspace/load.sql
.\.venv\Scripts\python scripts\benchmark.py --label source_x4  # writes results/timings/ and results/plans/
```

## Results

### Source schema, ×4 (today's size)

| Query | Rows returned | Runs | Cold | Warm median | p95 | Worst | Target met? |
|---|---|---|---|---|---|---|---|
| Q1 specialty volume | 864 | 1 + 10 | 2.42 s | **1.79 s** | 2.32 s | 2.32 s | No |
| Q2 diagnosis–procedure pairs | 555 | 1 + 10 | 4.14 s | **3.34 s** | 3.55 s | 3.55 s | No |
| Q3 readmission rate | 12 | 1 + 10 | 2.14 s | **1.71 s** | 2.06 s | 2.06 s | No |
| Q4 revenue | 312 | 1 + 10 | 0.93 s | **0.68 s** | 0.77 s | 0.77 s | Yes |

### Source schema, ×12 (3× growth)

| Query | Rows returned | Runs | Cold | Warm median | p95 | Worst | Target met? |
|---|---|---|---|---|---|---|---|
| Q1 specialty volume | 864 | 1 + 10 | 3.15 s | **2.93 s** | 3.18 s | 3.18 s | No |
| Q2 diagnosis–procedure pairs | 555 | 1 + 10 | 11.87 s | **10.51 s** | 11.42 s | 11.42 s | No |
| Q3 readmission rate | 12 | 1 + 10 | 4.60 s | **4.20 s** | 4.90 s | 4.90 s | No |
| Q4 revenue | 312 | 1 + 10 | 1.56 s | **1.28 s** | 2.21 s | 2.21 s | No |

### Growth, ×4 → ×12 (data grew 3×)

| Query | Warm median growth | What the plan shows |
|---|---|---|
| Q1 | 1.6× | Switched from 1 process to 3 parallel processes. The wait grew less than the data; the CPU used roughly tripled. |
| Q2 | 3.1× | Same plan, three times the rows: the join produces 2.8 million rows, sorted on disk (≈ 300 MB of temporary files per run). |
| Q3 | 2.5× | Comparisons discarded grew 4.9× (6.5 M → 32.3 M), faster than the data, but each is cheap. |
| Q4 | 1.9× | Same parallel plan; fixed per-query costs weigh more at the smaller size. |

**Loading the extract** (`load.sql`, including `ANALYZE`): about 10 s at ×4 and about 46 s at ×12.

## Why the source is slow

Reading from disk is not the main cost: cold runs are only 7–36% slower than warm runs (0.2–1.4 s). The plans show the same pattern in all four queries:

1. **Every run reads every row of the tables it touches.** No query can use an index to skip rows, because each one summarises the whole history.
2. **Most of the time goes into sorting and hashing hundreds of thousands to millions of rows, to return 12 to 864 rows.** At ×4, Q1 spends about 50 ms reading encounters and about 1.5 s sorting them to count distinct patients.
3. **The sorts do not fit in memory** (`work_mem` is 4 MB), so they spill to temporary files on disk: about 29 MB per run for Q1 and about 100 MB for Q2 at ×4, three times that at ×12.
4. **The work is repeated in full on every run**, by every person who asks.

This repeated, whole-table work happens **on the server the clinical systems depend on**. At ×12 a single run of Q1, Q2 or Q4 occupies three processes on a two-CPU machine. Shorter waits through parallelism do not mean less load.

## Before / after

| Query / stage | Before (×4) | Before (×12) | After (×4) | After (×12) | Change |
|---|---|---|---|---|---|
| Q1 specialty volume | 1.79 s | 2.93 s | — | — | — |
| Q2 diagnosis–procedure pairs | 3.34 s | 10.51 s | — | — | — |
| Q3 readmission rate | 1.71 s | 4.20 s | — | — | — |
| Q4 revenue | 0.68 s | 1.28 s | — | — | — |
| Refresh of the reporting layer | n/a | n/a | — | — | — |

## Caveats

- **The scaled data is not production.** It is the sample copied onto other patients (ADR-001). Every data problem keeps its rate, but timings describe this extract on this container, not the client's server.
- **×12 is denser than any real hospital:** about 41 visits per patient over two years, against about 12 implied by the brief's production figures. **Readmission rates computed at ×12 are artefacts and are not reported.** Q3's ×12 timing is an upper bound, because part of its work grows with visits per patient.
- **No performance cliff was found at ×12.** The data (885 MB) still largely fits in memory. Growth beyond ×12, or a server busy with clinical work, was not tested.
- **The timer measures one person's wait, not server load.** Queries were run one at a time on an otherwise idle database. Several people running them together, alongside clinical traffic, would be slower; this was not measured.
- **`EXPLAIN ANALYZE` times run higher than the client timer** (for example, Q2 at ×4: 4.4 s against 3.3 s), because measuring each step adds overhead. Plans are used to explain where time goes, not as the timing.
- **The answers are not cleaned.** The source queries deliberately run on the data as it is (known issues are listed at the top of each file). Correctness is compared separately once the reporting layer exists.
- **The 1-second target is my assumption** and has not been confirmed with the client.
