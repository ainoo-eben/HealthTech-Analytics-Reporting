# Data findings — HealthTech Analytics

> **Status: in progress.** Covers the schema constraint check and the referential-integrity check on the sample extract.
> Column-level profiling, duplicates, validity, time logic, billing semantics and provider history are still to come. The risk ranking will be revisited as findings are added.

> Author: Ainoo Ebenezer (Data Engineer)
 
> Last updated: 2026-12-01

## Summary

The clinical extract loads without a single rejected row, but **"loads cleanly" is not the same as "is clean."** The database enforces nothing beyond row IDs: there are no foreign keys, no uniqueness rules on business fields and no value checks. As a result, three relationships are broken in the data:

- **335 encounters** point to a patient or provider record that does not exist. The evidence shows these are **real, billed and paid visits**, so they must be kept.
- **311 bills ($636k charged)** point to an encounter that does not exist, and **none of them was ever paid**.

All broken references use **separate ID number blocks** far outside the normal ranges, which points to a second source or placeholder records rather than deletions or typing errors. The data covers **September 2024 to August 2026**.

The effect on leadership numbers is small in size (0.07–0.24%) but **depends on choices that are easy to make silently.** A plain join drops these rows without warning, and the effect on revenue depends on whether "revenue" means amounts charged or amounts paid.

## Reconciliation

Stage: CSV extract → `clinical` schema (`load.sql`), sample size.

| Stage | Table | Rows | Delta | Reason |
|---|---|---|---|---|
| CSV → clinical | billing | 136,612 | 0 | — |
| CSV → clinical | departments | 33 | 0 | — |
| CSV → clinical | diagnoses | 255,612 | 0 | — |
| CSV → clinical | encounters | 138,688 | 0 | — |
| CSV → clinical | patients | 40,520 | 0 | — |
| CSV → clinical | procedures | 126,377 | 0 | — |
| CSV → clinical | providers | 318 | 0 | — |
| CSV → clinical | specialties | 12 | 0 | — |

Every value parsed into its declared type, so there are no malformed dates, booleans or amounts. Later stages (staging → reporting) will be added here.

## Findings, ranked by risk

### F-01: The clinical database enforces no relationships or business rules — Severity: High (root cause)

- **What it is:** The only constraints in the `clinical` schema are the 8 primary keys. There are no foreign keys on the 10 columns that link the tables (for example encounter → patient, bill → encounter), no `UNIQUE` rule on any business field, no `NOT NULL` apart from the keys, and no `CHECK` rules on values or dates.
- **How I detected it:** I queried Postgres's own catalog (`pg_constraint`) rather than trusting the comments in `schema.sql`. The result was 8 rows, all of type `p` (primary key). See `sql/profiling/01_declared_constraints.sql`. I inferred the 10 relationships from the `_id` column names and confirmed them against the schema comments and business meaning. `departments.hospital_id` is excluded because there is no hospitals table.
- **Scale:** All 8 tables.
- **Effect on the client's number:** This rule doesn't change a number by itself. It is **why** every finding below can exist: the system accepts orphan records, duplicates, empty fields and impossible values without complaint.
- **What I did about it:** I treat no relationship as guaranteed, and I test each one in the data (F-02, F-03). Planned for the reporting layer: enforce keys and constraints there, without touching the clinical source.
- **Residual risk:** New kinds of bad data can enter the source at any time. The reporting load needs checks on every refresh, not just a one-off clean-up.

### F-02: 311 bills belong to encounters that do not exist ($636k charged, $0 paid) — Severity: Medium

- **What it is:** 311 billing rows (0.23%) reference 309 encounter IDs that are not in the encounters table. All of them fall in the range 2,000,451–2,099,463, while real encounter IDs run from 1,000,001 to 1,138,727. They are spread across the whole period (2024-09-08 to 2026-08-31).
- **How I detected it:** I used an anti-join (`NOT EXISTS`) from billing to encounters, then profiled the orphan rows by ID range, dates and amounts. See `sql/profiling/02_implied_relationships.sql` and `03_orphan_details.sql`.
- **Scale:** 311 bills. **$636,177.56 charged (0.24% of all charges)**. **$0.00 paid**, compared with 69.4% paid on normal bills.
- **Effect on the client's number:** These bills have no encounter, so they have no specialty and cannot appear in "revenue by specialty." With a plain inner join they **disappear silently**. If revenue is measured as **amounts charged**, specialty totals understate the overall charges by 0.24%. If revenue is measured as **amounts paid**, the effect is **zero**.
- **What I did about it:** Planned: keep them in the reporting layer as an explicit **"Unattributed"** line rather than dropping them, so the reporting totals still reconcile to the source. The revenue definition will be stated explicitly (still to decide, during billing profiling).
- **Residual risk:** I could not determine where these bills come from (see "Could not verify"). If they represent real activity recorded in another system, revenue attribution is incomplete.

### F-03: 335 encounters point to a patient or provider record that does not exist — Severity: Low–Medium

- **What it is:** 95 encounters (92 distinct IDs, range 999,000–999,996) reference patients that are not in the patients table, where real IDs run from 700,001 to 740,520. 240 encounters (218 distinct IDs, range 9,001–9,995) reference providers that are not in the providers table, where real IDs run from 3,001 to 3,318. No encounter has both problems. All are spread across the whole period.
- **How I detected it:** Anti-joins, then profiling the ID ranges, then comparing the orphan encounters with normal encounters on clinical detail and billing. See `sql/profiling/02`, `03` and `04_orphan_encounters_activity.sql`.
- **Scale:** 335 encounters (0.24%), with **$539k charged and $382k paid**.
- **Effect on the client's number:** These are **real visits**. They match normal encounters almost exactly: about 98% have a diagnosis (baseline 98.0%), 59–60% have a procedure (baseline 61.0%), about 98% are billed (baseline 98.0%), and 65–73% of charges were paid (baseline 69.4%). The risk is in how they are handled:
  - A join to patients would drop 95 visits from Q1 volumes. A join to providers would drop 240.
  - Readmission (Q3) is **not** blocked. Linking a patient's visits needs only `patient_id`, which is present. Only demographics (age, sex) are missing.
  - The 240 visits cannot be attributed to a provider, so they cannot be tied to provider department history.
- **What I did about it:** Planned: keep every one of them. In the reporting layer, point broken references at an explicit **"Unknown patient" / "Unknown provider"** row (a design option to be confirmed in an ADR), so totals stay complete and the gap is visible.
- **Residual risk:** If the missing IDs belong to a system that was left out of the extract, demographics and provider details for these visits cannot be recovered from this data.

## Looked wrong, is not wrong

| Apparent problem | Why it looks wrong | Why it is actually fine |
|---|---|---|
| 57,434 encounters (41.4%) have no `department_id` | A large share of empty values on a key field | The schema documents that this column was **added in a system upgrade partway through the extract window** and is empty before that. Every non-empty value is valid (0 orphans). This is expected, not an error. It is also the **main evidence for how much provider department history can be recovered**: the other ~59% of encounters record the department at the time of the visit. Still to check: whether the empty values stop at a single cut-over date. |
| Orphan rates of only 0.07–0.24% | Small enough to ignore | Not fine to ignore, but kept here as a caution. The size is small, yet these rows drop **silently** under a plain join, and F-02's effect depends entirely on the revenue definition. Small and silent is still a risk. |

## Could not verify

- **Where the orphan IDs come from.** The 999xxx patients, 9xxx providers and 2xxxxxx encounters sit in separate number blocks. That points to a second feeding system, placeholder or test values, or records left out of the extract. The data alone cannot tell which. **Question for Dr. Mensah's team:** does any system issue IDs in these ranges?
- **Whether the orphan bills represent real activity.** $0 paid across 311 bills over two years suggests not, but this cannot be confirmed without the billing team.
- **39 missing encounter IDs within the normal range** (1,000,001–1,138,727 leaves room for 138,727 IDs, but there are 138,688 encounters). These could be cancelled or unused IDs, or deleted records. Not yet investigated; to be checked with the uniqueness and duplicate step.
