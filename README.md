# HealthTech Analytics: reporting layer

A separate PostgreSQL reporting layer for HealthTech Analytics' clinical data. It answers four leadership questions in milliseconds, tracks provider department history, and never touches the clinical database.

Author: Ainoo Ebenezer (Data Engineer)

## Deliverables

| Deliverable | Where |
|---|---|
| Written diagnosis: Q1–Q4 on the source, with timings | `sql/source/`, `docs/measurement_report.md` (before) |
| Findings memo: every problem, how detected, impact, ranked by risk | `docs/data_findings.md` |
| ERD of the source and of the reporting design | `docs/erd.md` |
| DDL, load and refresh logic | `sql/reporting/00_admin_setup.sql`, `01_schema.sql`, `02_refresh.sql`, `scripts/refresh.py` |
| Q1–Q4 on the reporting layer, with timings at 4× and 12×, explained for a non-DBA | `sql/reporting/queries/`, `docs/measurement_report.md` |
| Decision notes (ADRs) | `decisions/ADR-001` to `ADR-006` |
| NoSQL memo | `docs/nosql_memo.md` |
| One-page memo to Dr. Mensah | `docs/client_memo.md` |
| Improvement beyond the brief (data-quality gate) | `docs/improvement.md`, built into the refresh |
| How to run, schedule and recover the layer | `docs/reporting_layer.md` |

## Headline results

| | Source (4× / 12×) | Reporting layer (4× / 12×) |
|---|---|---|
| Q1 specialty volume | 1.79 s / 2.93 s | 0.004 s / 0.004 s |
| Q2 diagnosis–procedure pairs | 3.34 s / 10.51 s | 0.003 s / 0.005 s |
| Q3 readmission rate | 1.71 s / 4.20 s | 0.005 s / 0.004 s |
| Q4 revenue | 0.68 s / 1.28 s | 0.005 s / 0.005 s |
| Nightly refresh (median) | — | 36.8 s / 116.5 s |

Warm medians, plus one cold run each; method in `docs/measurement_report.md`. Five reliability tests pass (`results/tests/`).

## Repository layout

```
schema.sql, load.sql, docker-compose.yml   given: clinical schema, loader, server (unchanged)
data/                                      given CSVs and scaled copies (gitignored: patient-level data)
scripts/scale_up.py                        grows the sample with the same problems (ADR-001)
scripts/benchmark.py                       cold + warm timings and query plans
scripts/run_all.py                         one command: setup, refresh, reconcile, export Q1–Q4
scripts/refresh.py                         nightly refresh runner (one transaction, logged)
scripts/test_reporting.py                  reliability tests
scripts/export_answers.py                  saves query answers as CSV
sql/profiling/                             the queries behind every finding
sql/source/                                Q1–Q4 on the clinical schema as-is
sql/experiments/                           placement experiment (ADR-002)
sql/reporting/                             reporting layer: setup, schema, refresh, queries, checks
results/                                   answers, timings, query plans, test runs (aggregates only; counts below 11 shown as "<11")
decisions/                                 ADRs
docs/                                      findings, ERDs, measurement report, memos, runbook
```

## Reproduce

Requires Docker and Python 3.13 (`.python-version`). The database image is pinned to `postgres:16.16`, the version all timings were measured on.

```powershell
copy .env.example .env                                   # then set your own password
docker compose up -d
python -m venv .venv; .\.venv\Scripts\python -m pip install -r requirements.txt

# clinical data at the default scale (4x)
.\.venv\Scripts\python scripts\scale_up.py --factor 4
docker compose exec -w /workspace/data/scaled/x4 db psql -U healthtech -d healthtech -v ON_ERROR_STOP=1 -f /workspace/schema.sql
docker compose exec -w /workspace/data/scaled/x4 db psql -U healthtech -d healthtech -v ON_ERROR_STOP=1 -f /workspace/load.sql

# reporting layer and report, in one command:
# setup -> refresh -> reconciliation (all 0) -> Q1–Q4 CSVs in results/answers/latest/
.\.venv\Scripts\python scripts\run_all.py

# or step by step
docker compose exec db psql -U healthtech -d healthtech -f /workspace/sql/reporting/00_admin_setup.sql
docker compose exec db psql -U healthtech -d reporting  -f /workspace/sql/reporting/01_schema.sql
.\.venv\Scripts\python scripts\refresh.py

# measure and test
.\.venv\Scripts\python scripts\benchmark.py --label source_x4
.\.venv\Scripts\python scripts\benchmark.py --label reporting_x4 --queries "sql/reporting/queries/q*.sql" --dbname reporting --search-path rpt
.\.venv\Scripts\python scripts\test_reporting.py
```

For 3× growth, repeat with `--factor 12` and `x12`, then run `run_all.py` again (it re-applies the read grant that reloading the source removes).

## Data protection

Patient-level data never enters the repository: `data/`, `.env` and working notes are gitignored, and only aggregate answers are committed. `scripts/export_answers.py` (and so `run_all.py`) writes any count of people, visits or bills between 1 and 10 as `<11`, so no exported group can single out a few patients. Rows with full identifiers exist only inside the databases (`clinical`, and the nightly copy in `staging`).
