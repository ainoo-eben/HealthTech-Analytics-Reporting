# ADR-006: Track provider department history as a type 2 slowly changing dimension, and take each visit's department from the visit itself where it was recorded

- **Status:** Accepted
- **Date:** 2026-12-03
- **Decision owner:** Ainoo Ebenezer (Data Engineer)

## Context

Compliance requires that "reports about the past reflect where a provider was at the time, not today", tracked "from now on, built in from the start". The source keeps only each provider's **current** department, and every move overwrote the old value.

Profiling (F-05, F-06) established four things:
- The visit's stored specialty is the provider's **current** specialty, not the specialty at the time of the visit.
- A system upgrade began recording the department on every visit from **1 July 2025** (0% before, 100% after).
- 29 of 318 providers worked in two departments after the upgrade. Their moves were gradual: 19 worked in both departments for 72–326 days.
- Moves before July 2025 left no trace: an estimated ~20 providers and ~2,600 visits are affected.

Departments map one-to-one to specialties by name (Cardiology at each of three hospitals → the Cardiology specialty).

- (+) **Assumptions:**

| Assumption | Verified? | How |
|---|---|---|
| A provider's current department equals the last department observed on their visits | Yes | True for all 29 movers (`sql/profiling/10_provider_movers.sql`) |
| A department's type is its specialty | Yes | Department names equal specialty names; provider specialty equals current department type for 318 of 318 |
| Before July 2025, a provider's department at the cut-over is the best available estimate | No | No earlier record exists. Stated as an estimate with a confidence label |
| A daily refresh is frequent enough to capture moves | Partly | Moves are rare (about 2 a month) and gradual. A move is dated to the refresh that sees it, at most one day late |

## Decision

1. **`rpt.dim_provider` is a type 2 slowly changing dimension.** It has one row per provider per period, with `valid_from` / `valid_to` (half-open), `is_current`, `change_source` and `confidence`. It is **never rebuilt**: it is the one dimension that keeps state between refreshes.
2. **First load, back-filled from evidence.** A provider seen in another department after the upgrade gets an earlier row for it, ending the day after their last visit there. The earliest row is extended back in time, labelled confidence **medium** for providers who never moved and **low** for movers. Nothing earlier is invented.
3. **Every refresh after that** compares each provider's current department with their open row. On a change, it closes the open row today and opens a new one from today (`change detected at refresh`, confidence **high**). New providers get a row. Name and active-flag changes overwrite the current row, because they need no history.
4. **Each encounter's department at the time** follows a fixed order of preference, stored with its source in `department_source`:
   1. the department **recorded on the visit** (from July 2025);
   2. else the provider's history row valid on the admission date (**estimated**);
   3. else Unknown.

   The specialty at the time is that department's type. The front end's stored specialty is kept alongside as `recorded_specialty_key`, for comparison.

## Alternatives considered

### Alternative A: Overwrite (type 1): keep only the current department

- **How it would work:** The reporting provider table mirrors the source.
- **Why it is attractive:** Simple. It is what the source does.
- **Why rejected:** It is exactly the behaviour compliance flagged. Past visits move whenever a provider moves.

### Alternative B: Daily snapshot of the providers table

- **How it would work:** Store a full copy of all providers every night, and look up the copy for the visit date.
- **Why it is attractive:** Trivial to load, with no change-detection logic.
- **Why rejected:** It is 318 rows a night for one or two changes a month: about 116,000 rows a year that say "nothing changed". Every lookup needs "latest snapshot on or before this date" logic. A type 2 table holds the same facts in a few hundred rows and supports a simple date-range join.

### Alternative C: Department on the visit only, with no provider history table

- **How it would work:** Rely on `encounters.department_id`, which the source records from July 2025.
- **Why it is attractive:** The visit field is the best evidence there is, and it needs no tracking logic.
- **Why rejected as the only mechanism:** It says nothing about visits before July 2025, and it records where a visit happened, not a provider's assignment. A provider with no visits in a period still has a department, and compliance asks for that history. If the front end ever stops filling the field, the history table still answers. That is why the visit field is preferred when present, with history as the fallback, and why a blocking check (`visit_department_missing_pct`) stops the refresh if the field goes missing.

### Alternative D: Infer pre-upgrade moves from patterns (for example a change in diagnoses treated)

- **How it would work:** Guess earlier moves statistically.
- **Why it is attractive:** It could recover some of the ~20 lost moves.
- **Why rejected:** The result could not be checked against anything, and it would present guesses as history. The brief asks for "here's my confidence level", not "a comfortable guess".

## Consequences

- **What this buys:**
  - Past visits stay with the specialty they belonged to when the provider moves.
  - Every visit says whether its department was recorded or estimated.
  - The Q1 summary shows how many visits in each cell rest on estimates (`encounters_estimated_department`).
- **What this costs:**
  - One stateful table that must never be truncated, and must be backed up with the reporting database.
  - A move is dated to the refresh that detects it (up to one day late). Two moves between refreshes collapse into one.
  - Gradual handovers, where a provider works in two departments at once, cannot be expressed as one department per period. That is why the visit's own department takes precedence after July 2025.
- **What it costs the client if I am wrong:** Visits before July 2025 for providers who moved unseen (~2,600, about 1.9% of visits) sit in the wrong specialty. This is labelled, not hidden.
- **What would make me revisit this:** HR or rota records of past assignments (which would replace the estimates), or a source-side change log of provider updates.

## What this survives

- (+) **Evidence / tests run:**
  - **Recoverability on the sample**, after removing duplicate visits:

    | Visits | Department source | Confidence | Moved to a different specialty than stored |
    |---|---|---|---|
    | 81,099 (58.6%) | recorded on the visit (from 1 July 2025) | High | 2,680 (3.3%) |
    | 57,235 (41.3%) | estimated from provider history (before July 2025) | Medium (non-movers) / Low (movers) | 3,401 (5.9%) |
    | 92 (0.1%) | unknown (missing provider, before July 2025) | None (stored specialty used) | — |

  - **History rows:** 289 providers with one row ("initial load", medium); 29 movers with 2 rows each ("back-filled", low); and the Unknown row.
  - **Change test** (`scripts/test_reporting.py`, test 4, on copies of both databases): provider 3003 moved 227 → 203. The old row was closed today and a new current row opened today. The provider's 856 pre-upgrade visits stayed in department 227. A third refresh with no change added no row.
  - **Blocking checks on every refresh:** no overlapping periods, and exactly one current row per provider. Both are 0 on every refresh so far.
- (+) **Challenges it withstands:**
  - **Re-running the refresh:** the back-fill only runs when the table is empty, and change detection finds nothing on unchanged data (identical fingerprints, test 1).
  - **Reloading the source:** history lives in the reporting database, so it is untouched by `schema.sql`.
  - **The honest-recoverability requirement:** each estimate carries its confidence, and the lost moves are quantified, not hidden (see `docs/data_findings.md`, F-06).
