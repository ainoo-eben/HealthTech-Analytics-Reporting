# ADR-005: Pre-compute one small summary table per question, plus the readmission flags on each encounter, during the nightly refresh

- **Status:** Accepted
- **Date:** 2026-12-03
- **Decision owner:** Ainoo Ebenezer (Data Engineer)

## Context

The baseline plans (`results/plans/source_x4/`, `source_x12/`) show where the time goes. Every source query reads entire tables and then sorts or hashes 0.5–2.8 million rows, to return 12 to 864 rows. Reading the data takes 50–150 ms. The rest is the work of grouping, de-duplicating and comparing, repeated for every person who asks. At 3× scale every question missed the 1-second target (Q2: 10.5 s).

Q1's "distinct patients" cannot be added across groups: a patient seen in January and in February counts once per month but only once for both months. Q3's readmission check compares each discharge with the patient's other visits: 32 million comparisons at 3×.

The team's own proposal was to add indexes to the clinical database.

- (+) **Assumptions:**

| Assumption | Verified? | How |
|---|---|---|
| Leadership asks these four questions at these grains (specialty × month × visit type, etc.) | Partly | The brief's wording. New groupings need the fact tables (still available) |
| Answers as of last night are acceptable | No | Same assumption as ADR-002 |
| Target: each answer in under 1 second | No | My assumption (`docs/measurement_report.md`), from "instantly" and "mid-meeting" |

## Decision

During each refresh, after the facts are built, I compute **one summary table per question**, at exactly the grain the question asks for:

| Summary table | Question | Rows (any scale) |
|---|---|---|
| `rpt.agg_visits_month` | Q1 | 864 |
| `rpt.agg_diagnosis_procedure` | Q2 | 300 |
| `rpt.agg_readmission_month` | Q3 | ~1,150 |
| `rpt.agg_revenue_month` | Q4 | 312 |

The expensive readmission comparison is done **once per encounter** and stored as flags on `rpt.fact_encounter`, one per definition. Q3 summarises **counts** (index stays, readmissions) rather than rates, so they can be summed over any set of months. Distinct patients are stored only at the exact grain asked.

The summaries are ordinary tables with primary and foreign keys. They are rebuilt in the same transaction as the facts, and reconciled to them before commit.

## Alternatives considered

### Alternative A: Indexes on the clinical database (the team's proposal)

- **How it would work:** Add indexes to `encounters`, `billing` and the other tables.
- **Why it is attractive:** No new tables. It is the first idea most teams have.
- **Why rejected:** It touches the clinical database, which leadership ruled out, and every index slows the inserts that bedside systems make. It would not help much either: Q1–Q4 summarise **the whole history**, so Postgres must read every row whatever indexes exist. The plans show the cost is in sorting and grouping, not in finding rows. Reports would still run on the clinical server.

### Alternative B: Facts only, with indexes, and no summaries

- **How it would work:** Clean, well-indexed fact tables in the reporting database; each report aggregates them on demand.
- **Why it is attractive:** Fully flexible, and nothing extra to keep in step.
- **Why rejected:** It removes the clinical load and the data problems, but not the work. Each report would still group hundreds of thousands to millions of rows (the same pattern that took 1.7–10.5 s at 3×), and the time would keep growing with the data. The facts stay available for new questions; the four known questions get summaries.

### Alternative C: Materialized views

- **How it would work:** Define each summary as a materialized view and refresh them nightly.
- **Why it is attractive:** The definition is the query itself, and PostgreSQL handles the rebuild.
- **Why rejected:** Close to the chosen option. Plain tables were preferred for three reasons:
  - **Constraints:** they can carry primary and foreign keys, which materialized views cannot.
  - **One readable build:** they are built in one ordered, transactional refresh script with the facts.
  - **Checked before commit:** reconciliation checks run on them before anyone can read them.

  It is a reasonable alternative if the team prefers it.

### Alternative D: Cache whole report results (for example as JSON documents)

- **How it would work:** Store each finished report as a document and serve it as-is.
- **Why it is attractive:** The fastest possible read.
- **Why rejected:** The summaries already answer in about 5 ms. A cached document cannot be filtered or re-grouped without rebuilding it, and it duplicates logic outside the database (see `docs/nosql_memo.md`).

## Consequences

- **What this buys:** Every question answers in **3–5 ms warm and under 35 ms cold, at both 4× and 12×**. The summaries do not grow with the data, so 3× growth costs nothing at report time. Readmission rates can be compared across four definitions side by side.
- **What this costs:**
  - The work moves into the nightly refresh (37 s at 4×, about 2 minutes at 12×).
  - A question at a new grain (for example weekly, or by hospital) needs either a query on the fact tables or a new summary.
  - The summaries are as old as the last refresh.
- **What it costs the client if I am wrong:** If leadership mostly asks new, ad-hoc questions, the summaries help less. Those questions still run on the clean fact tables, away from the clinical system, but they will take seconds, not milliseconds.
- **What would make me revisit this:** Frequent requests for new groupings (add summaries, or index the facts for them), or same-day data needs (refresh more often).

## What this survives

- (+) **Evidence / tests run:** warm medians from `results/timings/`, source → reporting layer:

  | Question | Source 4× | Layer 4× | Source 12× | Layer 12× |
  |---|---|---|---|---|
  | Q1 | 1.791 s | 0.004 s | 2.930 s | 0.004 s |
  | Q2 | 3.338 s | 0.003 s | 10.511 s | 0.005 s |
  | Q3 | 1.711 s | 0.005 s | 4.201 s | 0.004 s |
  | Q4 | 0.682 s | 0.005 s | 1.281 s | 0.005 s |

  Summary totals equal fact totals on every refresh (blocking checks `reconcile_summary_visits` and `reconcile_summary_revenue`).
- (+) **Challenges it withstands:**
  - **Non-additive distinct counts:** stored at their own grain; the Q1 query does not sum them.
  - **Rates:** Q3 sums counts, then divides; monthly rates are never averaged.
  - **3× growth:** report time is flat (4 ms → 4 ms); refresh time grows linearly.
