# ADR-003: The central table holds one row per real encounter; bills get their own table at one row per bill

- **Status:** Accepted
- **Date:** 2026-12-03
- **Decision owner:** Ainoo Ebenezer (Data Engineer)

## Context

The grain (what one row of the central table means) decides which questions can be answered without double counting. Three of the four questions count or link **visits**:
- Q1 counts visits and distinct patients;
- Q2 pairs the diagnoses and procedures **of a visit**;
- Q3 links one discharge to a later admission.

Q4 sums **bills**. A visit has 0, 1 or occasionally 2 bills, and 311 bills (sample) have no visit at all (F-10).

The data also contains rows that look like visits but are not separate ones: 262 duplicate encounters (F-09). And 335 real visits point to a patient or provider record that does not exist (F-13).

- (+) **Assumptions:**

| Assumption | Verified? | How |
|---|---|---|
| A duplicate encounter (same patient, provider, visit type and admission date) is one visit recorded twice | Partly | 262 pairs, about 50× what chance would give at this volume; cannot be confirmed without the source system |
| Visits with a missing patient or provider record are real visits | Yes | They match normal visits on diagnoses, procedures, billing and payment rates (`sql/profiling/04_orphan_encounters_activity.sql`) |
| Revenue is attributed to the specialty of the visit the bill belongs to | Partly | The only link between money and specialty in the source. Finance's definition not confirmed |

## Decision

The central fact, `rpt.fact_encounter`, has **one row per real encounter**:
- Duplicate encounters are moved to `rpt.quarantine_encounter`, with the ID of the kept twin. Nothing is deleted silently.
- Visits whose patient, provider or department is missing are **kept**, pointing at an explicit "Unknown" row in that dimension.

Bills live in a second fact, `rpt.fact_billing`, at **one row per bill**, linked to the encounter where one exists. Exact duplicate bills go to `rpt.quarantine_billing`. Bills with no encounter stay, under an "Unattributed" specialty.

## Alternatives considered

### Alternative A: One row per encounter-and-diagnosis

- **How it would work:** The central table repeats the visit once for each diagnosis.
- **Why it is attractive:** Q2 becomes a simple join to procedures.
- **Why rejected:** Every visit would appear about 1.8 times, so Q1 volumes and Q4 revenue would need de-duplication in every query. One forgotten `DISTINCT` doubles a number leadership acts on. Q2 is better served by bridge tables (ADR-004).

### Alternative B: Bills as the central table

- **How it would work:** One row per bill, with visit details copied onto it.
- **Why it is attractive:** Revenue is the most direct question.
- **Why rejected:** About 2% of visits have no bill and would disappear from Q1 and Q3. Visits with two bills would count twice. Grain mismatches like this are a classic cause of silently wrong totals.

### Alternative C: One flat table per question

- **How it would work:** Four independent result tables, each built straight from the source.
- **Why it is attractive:** Each question becomes one fast lookup.
- **Why rejected:** No shared record of what a "visit" is: each table would apply the cleaning rules separately and could disagree. It is also the "black box" pattern the client rejected from the contractor. The layer does pre-compute one summary per question (ADR-005), but always **from** the shared fact tables.

### Alternative D: Keep duplicates and orphans out of the fact entirely

- **How it would work:** Drop anything suspicious during the load.
- **Why it is attractive:** A "clean" table.
- **Why rejected:** The 335 orphan-reference visits are real activity, and dropping them would under-count volumes. Dropped rows also cannot be reconciled. Quarantine tables keep every removed row traceable.

## Consequences

- **What this buys:**
  - Q1 and Q3 are simple counts on one table.
  - Every source row is accounted for: fact + quarantine = source, checked as a blocking test on every refresh.
  - Revenue is never forced into the visit grain.
- **What this costs:**
  - Two fact tables to keep consistent.
  - Bills on a quarantined duplicate encounter must be re-pointed to the kept twin (done in the refresh).
- **What it costs the client if I am wrong:** If some "duplicates" are genuine second visits on the same day, Q1 under-counts by up to 0.19% and Q3 loses some same-day returns. The quarantine table lets them be restored without a redesign.
- **What would make me revisit this:** Evidence from the source system that same-day repeat visits with the same provider are legitimate, or a need for reporting at the diagnosis or procedure-line level.

## What this survives

- (+) **Evidence / tests run:**
  - Reconciliation, sample (`results/tests/reconciliation_sample.txt`):
    - encounters: 138,688 source = 138,426 fact + 262 quarantined;
    - bills: 136,612 = 136,192 + 420;
    - charged: $265,274,207.01 = $264,401,386.41 + $872,820.60.

    Same result at 4× and 12×, with 0 unexplained on every line.
  - Q1 summary visits equal fact visits exactly, checked as a blocking test on every refresh.
  - The 92 visits with an unknown patient and the 240 with an unknown provider (sample) are kept and flagged (`dq_flags`).
- (+) **Challenges it withstands:**
  - **Distinct patients:** counted on the fact at the exact grain asked (specialty × month × visit type), never summed across groups.
  - **Readmission:** linking works on the deduplicated fact, so duplicate visits no longer create fake 0-day readmissions.
  - **3× growth:** the grain does not change with volume.
