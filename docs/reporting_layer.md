# The reporting layer: how it works, how to run it, how to recover it

Written so that someone other than its author can run, check and repair it. Design reasons are in `decisions/ADR-002` to `ADR-006`; diagrams in `docs/erd.md`.

## 1. In one picture

```
 CLINICAL DATABASE (healthtech)            REPORTING DATABASE (reporting)  <- analysts connect here only
 ┌──────────────────────────┐             ┌──────────────────────────────────────────────────────────┐
 │ clinical.* (8 tables)    │  02:00 one  │ src.*      foreign tables (a window onto clinical, no data)│
 │ untouched: no objects,   │──read-only──▶│ staging.*  tonight's snapshot of the 8 tables           │
 │ only a read-only login   │  snapshot   │ rpt.*      dimensions, facts, bridges, 4 summaries        │
 └──────────────────────────┘             │ ops.*      refresh log, data-quality checks and results   │
                                          └──────────────────────────────────────────────────────────┘
```

Every night, `scripts/refresh.py` runs `sql/reporting/02_refresh.sql` as **one transaction**:

| Step | What happens | Touches clinical? |
|---|---|---|
| 1. Staging | Copy the 8 clinical tables into `staging`, in one consistent snapshot | **Reads once** |
| 2. Dimensions | Upsert specialties, departments (mapped to their specialty), patients (matched identity, no names), diagnoses (codes normalised), procedures, dates | No |
| 3. Provider history | First load: back-fill from visit departments. Then on every refresh: detect department changes and add a new history row (ADR-006) | No |
| 4. Facts | Quarantine duplicates; build `fact_encounter` (department and specialty at the time, readmission flags), the two bridges, `fact_billing`; then the four summaries | No |
| 5. Checks | Re-validate all foreign keys in bulk; run 17 data-quality checks; **any blocking failure rolls everything back** | No |
| 6. Statistics | Refresh the planner's statistics on the new tables | No |

If anything fails, nothing is replaced: reports keep showing the last good refresh.

## 2. Cleaning rules: what the layer does with each finding

The source is never changed. Rules apply to the reporting copy, and every removed row stays traceable.

| Finding | Rule in the layer | Where to see it |
|---|---|---|
| F-02 "expired" flag unreliable | Not corrected. Readmission is reported with and without disposition-based exclusions, side by side | `dim_readmission_definition`, Q3 |
| F-03 negative stays, open stays | Kept and flagged. Negative and open stays cannot start an inpatient readmission window | `fact_encounter.dq_flags` |
| F-04 duplicate patient registrations | Patients matched on normalised name + birth date into `person_key`. Original IDs kept. Both counts shown | `dim_patient.person_key`, Q1 `distinct_persons`, Q3 matched definition |
| F-05 stored specialty is the provider's current one | Specialty taken from the department at the time; stored value kept for comparison | `fact_encounter.specialty_key` vs `recorded_specialty_key` |
| F-06 history only from 1 July 2025 | Visit's own department when recorded; else provider history (estimated, with confidence) | `department_source`, `dim_provider.confidence` |
| F-07 duplicate bills | Exact copies moved to quarantine; one kept | `quarantine_billing` |
| F-08 two ICD-10 formats, double-recorded diagnoses | Codes normalised to the dotted form; one row per diagnosis per visit | `bridge_encounter_diagnosis.source_rows` |
| F-09 duplicate encounters | Lowest ID kept; the other moved to quarantine; its bills follow the kept visit | `quarantine_encounter` |
| F-10 bills with no encounter | Kept, under "Unattributed" | `fact_billing.attributed_encounter_id IS NULL` |
| F-11 revenue definition open | Three measures side by side: charged, charged excluding written-off, paid | Q4 |
| F-12 multi-day "emergency" visits | Reported as recorded (unverified) | — |
| F-13 visits with a missing patient or provider | Kept; pointed at an explicit "Unknown" row | `patient_key = -1`, `provider_key = -1` |
| F-14 several "primary" diagnoses | Not used: Q2 uses all diagnoses | — |
| F-15 sex coded 10 ways | Mapped to female / male / unknown; `1`/`2` left unknown (convention unconfirmed) | `dim_patient.sex` |
| F-16 impossible birth dates | Birth year left empty when impossible; dates never guessed | `dim_patient.birth_year` |

Patient names, exact birth dates and cities are **not copied** into the reporting tables: none of the four questions needs them (data minimisation). They remain in `staging`, which analysts do not need access to.

## 3. Schedule

| Item | Value |
|---|---|
| When | **Daily at 02:00**, outside business hours (when the DBA allows load on the server) |
| How long | 13.5 s on the sample, **about 37 s at today's size (4×)**, about 2 minutes at 3× growth (12×) |
| Freshness | Reports show data as of the last successful refresh (normally that night) |
| Who is alerted | The person on call reads `ops.refresh_log`; a failed run exits non-zero so the scheduler can alert |

Scheduling uses the server's own task scheduler, so nothing new is installed. For example, on the database host:

```
# crontab: refresh the reporting layer every night at 02:00
0 2 * * *  cd /opt/healthtech-reporting && .venv/bin/python scripts/refresh.py >> logs/refresh.log 2>&1
```

## 4. Runbook

**One command** (from the repo root, container running, clinical data loaded): `scripts/run_all.py` runs the setup below (safe to re-run), the refresh, the reconciliation, and exports the Q1–Q4 answers. It stops at the first failure, and it does not export a report whose reconciliation is not all 0.

```powershell
.\.venv\Scripts\python scripts\run_all.py                                  # report in results/answers/latest/
.\.venv\Scripts\python scripts\run_all.py --label reporting_x4             # named output folder
.\.venv\Scripts\python scripts\run_all.py --skip-setup --no-export         # health check: refresh + reconciliation only
```

The nightly schedule runs `refresh.py` alone: setup is a one-time step and the reports are read from the database.

**First-time setup, step by step** (what `run_all.py` does before the refresh):

```powershell
python -m venv .venv; .\.venv\Scripts\python -m pip install -r requirements.txt
docker compose exec db psql -U healthtech -d healthtech -f /workspace/sql/reporting/00_admin_setup.sql   # DBA: read-only login + database
docker compose exec db psql -U healthtech -d reporting  -f /workspace/sql/reporting/01_schema.sql        # tables (safe to re-run)
.\.venv\Scripts\python scripts\refresh.py                                                               # first load
```

**Every night:** `python scripts/refresh.py`. On success it prints row counts and any data-quality warnings.

**Check the last refreshes and checks:**

```sql
SELECT refresh_id, status, started_at, message FROM ops.refresh_log ORDER BY refresh_id DESC LIMIT 5;
SELECT * FROM ops.dq_latest;               -- latest result of every check, failures first
```

**When a refresh fails:**

| Message | Meaning | What to do |
|---|---|---|
| `Refresh stopped by data-quality gate: encounters_drop_pct = …` | The source has far fewer encounters than last night: likely a partial extract | Check the source. Only if the drop is intended, raise the limit for one run: `UPDATE ops.dq_check SET max_allowed = 100 WHERE check_name = 'encounters_drop_pct';`, refresh, then set it back to 5 |
| `… visit_department_missing_pct …` | Visits are arriving without a department (front-end regression) | Report to the clinical system's owners; history falls back to estimates until fixed |
| `… reconcile_… ` | The layer lost or invented rows: a defect in the refresh logic | Do not override. Investigate `02_refresh.sql` |
| `permission denied` / `could not connect to server "clinical_src"` | The read-only login lost its grant (for example after the source was reloaded) | Re-run `00_admin_setup.sql` |
| `Another refresh is running` | Two refreshes started at once | Wait; only one runs at a time |
| Status `abandoned` in the log | A refresh process died (server restart, killed job) | Nothing was changed. The next refresh runs normally |

**Never truncate `rpt.dim_provider`.** It is the only place provider department history exists. Back it up with the reporting database.

**Tests and checks to run after any change to the refresh:**

```powershell
.\.venv\Scripts\python scripts\test_reporting.py      # 5 reliability tests (about 6 minutes at 4x)
docker compose exec db psql -U healthtech -d reporting -f /workspace/sql/reporting/checks/reconciliation.sql
```

## 5. Asking the questions

Connect to the `reporting` database. The four questions are in `sql/reporting/queries/`. Each reads one summary table and answers in milliseconds. For a question the summaries do not cover, query `rpt.fact_encounter`, `rpt.fact_billing` and the bridges directly. They are clean, keyed and away from the clinical system.

```sql
-- Example: inpatient volumes by hospital and month (not pre-computed; reads the fact table)
SELECT d.hospital_name, f.admission_month, count(*)
FROM   rpt.fact_encounter f JOIN rpt.dim_department d USING (department_key)
WHERE  f.visit_type = 'inpatient'
GROUP  BY 1, 2 ORDER BY 1, 2;
```
