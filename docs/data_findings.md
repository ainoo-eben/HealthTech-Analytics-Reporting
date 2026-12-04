# Data findings — HealthTech Analytics

> **Status: complete.** Profiling of the sample extract, plus what the reporting layer does about every finding. The cleaning rules are summarised in `docs/reporting_layer.md` (section 2), and the reconciliation below shows the effect of each one. Timings are in `docs/measurement_report.md`.

> Author: Ainoo Ebenezer (Data Engineer)

> Last updated: 2026-12-04

## Summary

The clinical extract loads without a single rejected row, but **"loads cleanly" is not the same as "is clean."** The database enforces nothing beyond row IDs (F-01), and the data shows the consequences:

- **The readmission number is the most exposed.** The system's own "patient died" flag is contradicted by a later visit 73% of the time (F-02). Visit dates include negative stays, encounters never closed and overlapping visits (F-03). About 460 patients are registered more than once, which hides readmissions under a second ID (F-04).
- **Reports about the past put some visits in the wrong specialty, and the error is hidden.** The specialty stored on each visit reflects the provider's **current** specialty, not the one at the time of the visit (F-05). Where providers worked in the past can be fully recovered only from **1 July 2025**, when a system upgrade began recording the department on each visit. Before that it can only be estimated (F-06).
- **Revenue is overstated by duplicate bills** (420 exact copies, $873k charged, F-07). Separately, 311 bills belong to no visit and were never paid (F-10).
- **The "conditions and treatments that go together" ranking is distorted.** The same diagnosis is stored under two code formats, and 2,100 visits carry it twice (F-08).

**Two definitions matter more than any data error:**

| Number | Definition A | Definition B | Difference |
|---|---|---|---|
| Readmission rate (early rough count) | any visit within 30 days of any discharge (the brief's wording): **about 24%** | inpatient discharge followed by inpatient admission: **about 7%** | about 3.4× |
| Revenue | amounts charged: **$265.3M** | amounts paid: **$183.6M** | about 31% |

Measured in the reporting layer (sample, duplicates removed): literal definition **24.9%**; inpatient-to-inpatient **8.9%**; inpatient excluding deaths, transfers and planned readmissions **6.9%** (6.93% once duplicate registrations are matched, which finds 20 more readmissions). Oncology's inpatient rate falls from 21.8% to 7.0% when planned readmissions are excluded.

For comparison, fixing the duplicate bills moves revenue by 0.33%. **These definitions need to be agreed before the numbers are used.** The data covers **1 September 2024 to 31 August 2026**.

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

Every value parsed into its declared type, so there are no malformed dates, booleans or amounts.

Stage: clinical → reporting layer (one refresh on the sample; `results/tests/reconciliation_sample.txt`). Every delta is explained; the same checks give 0 unexplained at ×4 and ×12, and the encounter, bill and charge lines run as **blocking checks on every refresh**.

| Stage | Item | Source | Reporting | Delta | Reason |
|---|---|---|---|---|---|
| clinical → reporting | encounters | 138,688 | 138,426 | 262 | duplicate encounters quarantined (F-09) |
| clinical → reporting | bills | 136,612 | 136,192 | 420 | exact duplicate bills quarantined (F-07) |
| clinical → reporting | charged | $265,274,207.01 | $264,401,386.41 | $872,820.60 | the duplicate bills (F-07) |
| clinical → reporting | paid | $183,612,932.65 | $183,016,148.43 | $596,784.22 | the duplicate bills (F-07) |
| clinical → reporting | unattributed charges | $636,177.56 | $633,471.79 | $2,705.77 | one duplicate pair among the orphan bills (F-07); the rest kept as Unattributed (F-10) |
| clinical → reporting | diagnosis rows | 255,612 | 253,510 links | 2,102 | 2,100 recorded twice in two code formats (F-08); 2 on duplicate encounters |
| clinical → reporting | procedure rows | 126,377 | 126,377 | 0 | — |

## Findings, ranked by risk

Ranking rule: how much the problem can move a number leadership acts on (readmission carries a financial penalty, so it weighs most, and history is a compliance requirement), multiplied by how silently it does so, adjusted for how confident the evidence is.

### F-01: The clinical database enforces no relationships or business rules — Severity: High (root cause)

- **What it is:** The only constraints in the `clinical` schema are the 8 primary keys. There are no foreign keys on the 10 columns that link the tables (for example encounter → patient, bill → encounter), no `UNIQUE` rule on any business field, no `NOT NULL` apart from the keys, and no `CHECK` rules on values or dates.
- **How I detected it:** I queried Postgres's own catalog (`pg_constraint`) rather than trusting the comments in `schema.sql`. The result was 8 rows, all of type `p` (primary key). See `sql/profiling/01_declared_constraints.sql`. I inferred the 10 relationships from the `_id` column names and confirmed them against the schema comments and business meaning. `departments.hospital_id` is excluded because there is no hospitals table.
- **Scale:** All 8 tables.
- **Effect on the client's number:** This rule doesn't change a number by itself. It is **why** every finding below can exist.
- **What I did about it:** I treat no relationship or rule in the source as guaranteed, and I test each one in the data. The reporting layer enforces them instead, without touching the source: primary keys, 12 foreign keys, CHECK constraints and one current row per provider (`sql/reporting/01_schema.sql`), plus 17 data-quality checks on every refresh, 9 of them blocking (`docs/improvement.md`).
- **Residual risk:** New kinds of bad data can enter the source at any time. The reporting load needs checks on every refresh, not just a one-off clean-up.

### F-02: The "patient died" discharge flag is contradicted by later visits 73% of the time — Severity: High

- **What it is:** 2,690 encounters have `discharge_disposition = 'expired'` (the patient died). For **1,970 of them (73%)**, the same patient has a later visit.
- **How I detected it:** For each patient, I ordered the visits by admission date and used a window function (`LEAD`) to look at the next visit after each discharge. See `sql/profiling/07_time_logic.sql`.
- **Scale:** 1,970 of 2,690 "expired" discharges.
- **Effect on the client's number:** Readmission logic should exclude patients who died, and the system also records `planned_readmission` (4,961 encounters), which should be excluded from a readmission penalty measure. **Because the death flag is wrong this often, neither disposition value can be trusted without clinical review.** Using them would change the readmission rate in a direction we cannot validate. Ignoring them leaves known holes in the definition open.
- **What I did about it:** The flag is left as recorded. Q3 reports four readmission definitions side by side (`rpt.agg_readmission_month`), with and without the disposition-based exclusions, so the effect of trusting the flag is visible: 8.9% inpatient, 6.9% excluding deaths, transfers and planned readmissions. The flag goes to the client for review (`docs/client_memo.md`).
- **Residual risk:** Either the disposition is mis-recorded, or patient IDs are reused or merged (see F-04). The data cannot tell which.

### F-03: Visit timelines contain impossible and incomplete dates — Severity: High

- **What it is:**
  - **180 encounters are discharged before they were admitted** (37 emergency, 41 inpatient, 102 outpatient), by up to 4 days.
  - **450 inpatient encounters have no discharge date**, with admissions spread from 2024-09-01 to 2026-08-31, so many were never closed.
  - **1,439 encounters overlap** the same patient's next admission.
- **How I detected it:** Length-of-stay checks by visit type and next-visit comparisons per patient. See `sql/profiling/07_time_logic.sql`.
- **Scale:** Up to 2,069 encounters (1.5%; the three groups may overlap), concentrated in inpatient and emergency visits.
- **Effect on the client's number:** Readmission is measured from discharge to the next admission. Negative stays and overlaps produce negative gaps. Open encounters can never start a readmission window, so their readmissions are silently missed.
- **What I did about it:** Flagged, not corrected: `discharge_before_admission` and `open_inpatient` in `rpt.fact_encounter.dq_flags`, and both are watched as warning checks (`discharge_before_admission_pct`, `open_inpatient_pct`). A stay with no discharge date is not an index discharge in any readmission definition.
- **Residual risk:** Some overlaps may be legitimate transfers. They cannot be separated from duplicate records without more information.

### F-04: About 460 patients are registered more than once — Severity: High

- **What it is:** 462 groups of patients share the same name (ignoring capitals and spaces) and date of birth under different IDs: 925 IDs where there should be 462, so **463 extra IDs**, with at most 3 per person. Names show case and spacing variants (`ZUWERA`, `Yeboah `).
- **How I detected it:** Grouped patients on normalised first name, last name and date of birth. See `sql/profiling/08_duplicates.sql`. **Why these are not chance:** with 2,800 name combinations and about 34,000 possible birth dates, random coincidences would produce about 8–9 matching pairs among 40,520 patients. We see 462, about 50 times more.
- **Scale:** 463 extra IDs (about 1.1% of the 40,506 patients with visits).
- **Effect on the client's number:** Distinct patient counts (Q1) are overstated by up to about 1.1%. More importantly, **a readmission is missed when the return visit is recorded under the person's other ID**, so the readmission rate (Q3) is understated, in the direction that matters for the penalty.
- **What I did about it:** `rpt.dim_patient.person_key` links registrations with the same normalised name and date of birth. The original patient IDs are kept. Q3 reports readmission with and without the matching (`inpatient_excl_matched`); matching finds 20 more readmissions in the sample.
- **Residual risk:** Name plus date of birth is a heuristic. A few matches will be different people, and duplicates with a mistyped birth date are not caught.

### F-05: The specialty stored on each visit is the provider's current specialty, not the specialty at the time — Severity: Medium–High

- **What it is:** `encounters.specialty_id` is complete and always valid, so it **looks** like a reliable record of the specialty for each visit. It isn't:
  - A provider's specialty always equals their **current** department (318 of 318), so a provider's specialty is overwritten when they move.
  - For the 29 providers who moved department after the upgrade, visit specialty disagrees with their current specialty **only 1.0% of the time, exactly the same rate as providers who never moved** (133 and 1,264 visits). If visit specialty were recorded at the time, movers' earlier visits would disagree far more.
  - After the upgrade, visit specialty disagrees with **the department the visit actually happened in** for 3.3% of visits (2,681), more than it disagrees with the provider's current specialty (1.0%).
- **How I detected it:** Compared the three places specialty is recorded (visit, provider, department at the time), split by period and by movers versus non-movers. See `sql/profiling/11_specialty_consistency.sql`.
- **Scale:** All specialty-based reporting. It affects movers' visits most (in the 14 months we can see, 3,649 visits, 4.5%, took place outside the provider's current department), plus about 1% disagreement across all visits.
- **Effect on the client's number:** Grouping Q1, Q3 and Q4 by the stored visit specialty **puts movers' past visits under the specialty they have today**. That is exactly the error the compliance requirement is meant to prevent, and it is hidden in a column that appears trustworthy.
- **What I did about it:** Each visit is attributed to the specialty at the time of the visit: from the department recorded on the visit (from July 2025), else from the provider's department history, else Unknown (`rpt.fact_encounter.department_source`). This changes the specialty of 4.4% of visits. Decision: ADR-006.
- **Residual risk:** The conclusion is inferred from the comparison rather than documented by the source, so confidence is medium–high. The 1% background disagreement may be entry errors or genuine cross-cover visits and cannot be resolved from the data.

### F-06: Provider department history is fully recoverable only from 1 July 2025 — Severity: Medium–High (compliance)

- **What it is:** `providers.department_id` keeps only the current department. Every move overwrote the previous value. The only time-of-visit record is `encounters.department_id`, which a system upgrade added on **1 July 2025**: 0% of visits have it from September 2024 to June 2025, and 100% from July 2025, with no gradual rollout.
- **How I detected it:** Monthly fill rate of the visit department, departments per provider after the upgrade, comparison with the current department, and the sequence of department switches for every provider who moved. See `sql/profiling/09_provider_department_history.sql` and `10_provider_movers.sql`.
- **What the evidence shows about moves:**
  - **29 of 318 providers (9%) worked in two departments** after the upgrade. For all 29, their current department equals the last department observed, so the current value is reliable. Only the past is missing.
  - The moves are **gradual, not single-date**: 2 clean transfers on one date, 8 handovers of 6–64 days, and **19 providers who worked in both departments for 72–326 days** before moving fully. A model that allows one department at a time cannot represent this.
  - 14 moves were between hospitals within the same department type. 15 changed department type, some clinically implausible (Psychiatry → Obstetrics, Cardiology → Obstetrics).
- **Recoverability:**

  | Period | Visits | What can be recovered | Confidence |
  |---|---|---|---|
  | From 1 July 2025 | 81,254 (58.6%) | **Fully.** Each visit records its department. | High |
  | Before 1 July 2025 | 57,434 (41.4%) | **Not recorded.** Best estimate: each provider's department at the start of July 2025. | Medium for the 289 providers who never moved afterwards. Low–medium for the 29 movers, some of whom were already mid-move at the cut-over. |
  | Moves before July 2025 | — | **Lost.** At the rate observed after the upgrade (about 2 movers a month), **about 20 providers (around 7%)** probably moved during the 10 unrecorded months without leaving a trace. By analogy with the 4.5% measured after the upgrade, **roughly 2,600 earlier visits** may be attributed to the wrong department. | Low (assumes a constant rate of moves) |

- **Effect on the client's number:** Today, any report about the past that uses the provider's current department puts about **1 in 22 recent visits (4.5%)** in the wrong department, and an unknown share of earlier visits.
- **What I did about it:** The department comes from the visit itself from July 2025. `rpt.dim_provider` (SCD type 2) records every department change from the first refresh onwards. Earlier periods are back-filled from the visits and labelled as estimates (`confidence` low for providers who moved, medium otherwise). No history is invented. Decision: ADR-006; tested in `scripts/test_reporting.py`, test 4.
- **Residual risk:** Earlier attributions remain estimates. Visits by the 240 encounters with unknown providers (F-13) cannot be tied to provider history, although those after July 2025 still carry a department.

### F-07: 420 bills are exact duplicates ($873k charged, $597k paid) — Severity: Medium–High

- **What it is:** 421 encounters have two bills, and in **420 of them the two bills are identical** (same encounter, amount, date and payer). Every other encounter has exactly one bill.
- **How I detected it:** Counted bills per encounter, then compared amount, date and payer within each encounter. See `sql/profiling/08_duplicates.sql` and `12_coding_lag_revenue_dob.sql`.
- **Scale:** 420 extra bills. **$872,820.60 charged and $596,784.22 paid (0.33% of each total).**
- **Effect on the client's number:** Revenue by specialty (Q4) is overstated by these amounts if every bill is summed.
- **What I did about it:** One copy per duplicate set is kept. The other copies go to `rpt.quarantine_billing` with the ID of the kept bill, so they stay traceable. Revenue falls by $872,820.60 charged and $596,784.22 paid, and the reconciliation explains the difference to the cent. Watched as a warning check (`duplicate_bills_pct`).
- **Residual risk:** A genuine second charge of the same amount on the same day would be wrongly removed. The pattern (always exactly two, always identical) makes this unlikely.

### F-08: The same diagnosis is stored under two code formats, and 2,100 visits carry it twice — Severity: Medium

- **What it is:** There are 37 distinct ICD-10 codes for only 20 diagnoses. **17 of the 20 appear both with and without the dot** (`R07.9` and `R079`). Each pair has exactly one description. **2,100 encounters record the same diagnosis twice**, once in each format.
- **How I detected it:** Compared codes with descriptions, then grouped diagnoses per encounter after removing the dot. See `sql/profiling/06_value_distributions.sql` and `08_duplicates.sql`.
- **Scale:** 17 of 20 diagnoses. 2,100 duplicate diagnosis rows.
- **Effect on the client's number:** For "which conditions and treatments go together" (Q2), every combination is **split across two codes**, so counts are understated and the ranking can come out wrong. The 2,100 double-recorded visits **count their combinations twice**.
- **What I did about it:** All codes are normalised to the dotted form by `rpt.normalise_icd10` (a deterministic mapping, high confidence), and the bridge keeps one row per diagnosis per encounter (`rpt.bridge_encounter_diagnosis`). Watched as a warning check (`undotted_icd10_pct`).
- **Residual risk:** Low. Procedure (CPT) codes were checked and are clean: 15 codes, 15 descriptions, one-to-one.

### F-09: 262 encounters are duplicates — Severity: Medium

- **What it is:** 262 pairs of encounters share patient, provider, visit type and admission date under different IDs.
- **How I detected it:** Grouped encounters on those four fields. See `sql/profiling/08_duplicates.sql`.
- **Scale:** 262 extra encounters (0.19%).
- **Effect on the client's number:** Each adds a fake visit to volumes (Q1) and a **fake same-day readmission** (a gap of 0 days) to Q3. Some of the overlaps in F-03 are likely these duplicates.
- **What I did about it:** The lowest encounter ID in each duplicate set is kept. The others go to `rpt.quarantine_encounter` with the ID of the kept encounter, and their bills are re-pointed to it. Duplicate visits therefore no longer count as visits or as readmissions. Watched as a warning check (`duplicate_encounters_pct`).
- **Residual risk:** Two genuine visits to the same provider on the same day are possible but rare.

### F-10: 311 bills belong to encounters that do not exist ($636k charged, $0 paid) — Severity: Medium

- **What it is:** 311 billing rows (0.23%) reference 309 encounter IDs that are not in the encounters table. All fall in the range 2,000,451–2,099,463, while real encounter IDs run from 1,000,001 to 1,138,727. They are spread across the whole period.
- **How I detected it:** An anti-join (`NOT EXISTS`) from billing to encounters, then profiling of ID ranges, dates and amounts. See `sql/profiling/02_implied_relationships.sql` and `03_orphan_details.sql`.
- **Scale:** **$636,177.56 charged (0.24% of all charges). $0.00 paid**, compared with 69.2% paid overall.
- **Effect on the client's number:** These bills have no visit, so no specialty, and a plain join drops them silently. If revenue means amounts charged, specialty totals understate charges by 0.24%. If it means amounts paid, the effect is zero.
- **What I did about it:** They are kept as an explicit "Unattributed (no matching encounter)" line in Q4, so revenue totals reconcile to the source. Watched as a warning check (`orphan_bills_pct`).
- **Residual risk:** If they are real activity recorded in another system, revenue attribution is incomplete.

### F-11: Payment status labels do not match the amounts, and the revenue definition changes the total by 31% — Severity: Medium

- **What it is:**
  - **82% of "outstanding" bills already have a payment** (22,583 of 27,444), which overlaps with "partially paid". **About 1 bill in 5 is "written off"** (19.8%).
  - Charges range from **−$23,317.01 to $49,438.13**, against a typical range of about $100–$10,000. **141 charges are zero or negative**, and **577 bills are paid more than was charged**.
  - Total revenue under each candidate definition (duplicate bills included / removed):

    | Definition | All bills | Duplicate copies removed |
    |---|---|---|
    | Amounts charged | $265,274,207.01 | $264,401,386.41 |
    | Charged, excluding written-off bills | $211,953,030.25 | $211,225,568.64 |
    | Amounts paid | $183,612,932.65 | $183,016,148.43 |

- **How I detected it:** Value distributions, typed amount checks and totals per definition. See `sql/profiling/06_value_distributions.sql`, `08_duplicates.sql` and `12_coding_lag_revenue_dob.sql`. (The text-based minimum and maximum in the column profile showed $100–$9,999, which was wrong. This is why amounts were rechecked as numbers.)
- **Scale:** Status semantics affect all 136,612 bills. 718 bills have anomalous amounts.
- **Effect on the client's number:** Revenue cannot be defined from `payment_status`. "Charged" versus "paid" changes total revenue by **about 31%**, a hundred times more than the duplicate bills.
- **What I did about it:** Revenue is calculated from the amounts, not the status. Q4 shows three measures side by side: charged, paid, and charged excluding write-offs. The recommended definition is amount paid (money actually received), to be agreed with finance (`docs/client_memo.md`). Zero or negative charges and payments above the charge are flagged on each bill (`rpt.fact_billing.dq_flags`); whether negative charges are refunds or errors is still unverified.
- **Residual risk:** Without the finance team's definitions, the choice of revenue measure is a judgement and will be stated as such.

### F-12: Most "emergency" visits last several days — Severity: Medium (unverified)

- **What it is:** 23,128 of 28,542 emergency visits (81%) span more than one day, with an average stay of 2.89 days (up to 25), almost identical to inpatient visits (2.86 days). Emergency visits normally last hours.
- **How I detected it:** Length of stay by visit type. See `sql/profiling/07_time_logic.sql`.
- **Scale:** 23,128 encounters.
- **Effect on the client's number:** If these are really admissions recorded as "emergency", the visit-type split in Q1 is wrong, and Q3 may under-count readmissions if only inpatient visits are treated as admissions.
- **What I did about it:** Nothing changed. The visit type is reported as recorded, and the question goes to Dr. Mensah's team (`docs/client_memo.md`).
- **Residual risk:** It may be legitimate: patients held in the emergency department awaiting a bed. The data cannot distinguish the two.

### F-13: 335 encounters point to a patient or provider record that does not exist — Severity: Low–Medium

- **What it is:** 95 encounters (92 distinct IDs, range 999,000–999,996) reference missing patients, where real IDs run from 700,001 to 740,520. 240 encounters (218 distinct IDs, range 9,001–9,995) reference missing providers, where real IDs run from 3,001 to 3,318. No encounter has both problems.
- **How I detected it:** Anti-joins, then ID-range profiling, then a comparison with normal encounters. See `sql/profiling/02`, `03` and `04_orphan_encounters_activity.sql`.
- **Scale:** 335 encounters (0.24%), with $539k charged and $382k paid.
- **Effect on the client's number:** These are **real visits**. They match normal encounters on diagnoses (about 98%), procedures (59–60% vs 61%), billing (about 98%) and share paid (65–73% vs 69.4%). A plain join would drop them from Q1 volumes. Readmission still works, because linking visits needs only `patient_id`. The 240 provider-less visits cannot be tied to provider history.
- **What I did about it:** Every one is kept. Broken references point to an explicit "Unknown patient" or "Unknown provider" row (key -1) and are flagged (`unknown_patient`, `unknown_provider`). Both are watched as warning checks.
- **Residual risk:** Demographics and provider details for these visits cannot be recovered from this data.

### F-14: 1,515 encounters have more than one "primary" diagnosis — Severity: Low–Medium

- **What it is:** 1,513 encounters have 2 primary diagnoses, and 2 have 3. Every encounter that has diagnoses has at least one primary.
- **How I detected it:** Counted primary diagnoses per encounter. See `sql/profiling/08_duplicates.sql`.
- **Scale:** 1,515 encounters (1.1%).
- **Effect on the client's number:** Any analysis based on "the primary diagnosis" (one candidate design for Q2) would count these visits 2–3 times. Some may be caused by the duplicate code formats in F-08.
- **What I did about it:** Kept as recorded (`is_primary` on `rpt.bridge_encounter_diagnosis`). Q2 pairs every diagnosis with every procedure through the encounter, so it does not depend on which diagnosis is primary. Decision: ADR-004.
- **Residual risk:** Low once the Q2 design is chosen.

### F-15: Sex is coded ten different ways, and two codes are ambiguous — Severity: Low

- **What it is:** Female appears as `F`, `f` or `Female` (13,655 patients). Male appears as `M`, `m` or `Male` (13,378). `1` and `2` (6,712) are ambiguous. `U` or empty means unknown (6,775).
- **How I detected it:** Value distribution. See `sql/profiling/06_value_distributions.sql`.
- **Scale:** All 40,520 patients. 6,712 cannot be mapped with confidence.
- **Effect on the client's number:** None of the four questions uses sex. It matters for demographic reporting and for patient matching.
- **What I did about it:** The text variants are mapped to female, male or unknown in `rpt.dim_patient`. `1` and `2` are mapped to unknown until the source system's convention is confirmed. The international standard says 1 = male, but systems differ.
- **Residual risk:** Low for this engagement.

### F-16: Impossible dates of birth and future-dated procedures — Severity: Low

- **What it is:** **28 patients are born after the extract window ended**, and **70 would be older than 120** (earliest 1860-02-19, latest 2027-09-28). **112 procedures are dated after the extract window ended** (latest 2026-09-21), within 159 procedures dated after discharge.
- **How I detected it:** Column profile and date checks. See `sql/profiling/05_column_profile.sql`, `07_time_logic.sql` and `12_coding_lag_revenue_dob.sql`.
- **Scale:** 98 impossible birth dates. 112 future-dated procedures.
- **Effect on the client's number:** Low. Q2 combinations do not depend on the procedure date, and none of the four questions uses age.
- **What I did about it:** Flagged, not corrected: an impossible birth year (in the future, or more than 120 years before the data window) is stored as empty in `rpt.dim_patient`. Procedure dates are not carried into the reporting layer, because none of the four questions uses them.
- **Residual risk:** Low.

## Looked wrong, is not wrong

| Apparent problem | Why it looks wrong | Why it is actually fine |
|---|---|---|
| 57,434 encounters (41.4%) have no `department_id` | A large share of empty values on a key field | The column was **added in a system upgrade**, and the data shows a single clean cut-over on **1 July 2025** (0% before, 100% after). Every non-empty value is valid. See F-06. |
| 115 emergency encounters have no discharge date | Open encounters look unfinished | All were admitted between 2026-08-09 and 2026-08-31, so they were still in progress when the extract was taken. (Contrast with the inpatient open encounters in F-03, which go back two years.) |
| Diagnoses and procedures stop at encounter ID 1,136,302, while encounters go up to 1,138,727 | Looks like the most recent visits are not coded yet | No coding lag by date: August 2026 has 97.9% of visits with a diagnosis, the same as the 98.0% baseline. The visits without diagnoses (about 2%) are spread evenly across all months. Why the highest IDs carry no clinical detail is still open. |
| 314 diagnoses are dated after discharge | Events after the visit ended | Coding is often completed after the patient leaves (for example when lab results arrive). Plausible and expected; low effect. |
| 67% of "paid" bills were paid less than the charge | "Paid" suggests paid in full | Insurers, especially NHIS (about half of all bills), usually pay an agreed rate rather than the full charge. Consistent with normal hospital billing. Not confirmed with the finance team. |
| 1,645 patients (4.1%) are born after their registration date | Looks impossible | Hospitals often register expected babies before birth (antenatal registration). Likely partly legitimate; the rest cannot be separated (see "Could not verify"). |
| 318 providers but only 259 distinct names | Looks like duplicate providers | All 318 have a distinct NPI (national provider identifier), so these are different people who share common names. |
| 14 registered patients have no visits | Looks like missing activity | Registration without a visit in the period is normal. |
| Hospital name repeated on every department row | Duplicated data | A normalisation choice in the source (no hospitals table). Not an error, but noted for the reporting design. |
| Orphan rates of only 0.07–0.24% | Small enough to ignore | Not fine to ignore, but kept here as a caution: these rows drop **silently** under a plain join. Small and silent is still a risk. |

## Could not verify

- **Where the orphan IDs come from.** The 999xxx patients, 9xxx providers and 2xxxxxx encounters sit in separate number blocks: a second feeding system, placeholders, or records left out of the extract. **Question for Dr. Mensah's team:** does any system issue IDs in these ranges?
- **Whether the orphan bills and duplicate bills represent real money.** $0 paid on the orphan bills suggests not. The duplicate bills carry $597k "paid", which is almost certainly a duplicated record rather than money received twice. Neither can be confirmed without the finance team.
- **Why 73% of patients recorded as deceased have later visits** (F-02): a wrong disposition, or reused or merged patient IDs.
- **The date and nature of the system upgrade.** The schema says only "a system upgrade". The 1 July 2025 cut-over is inferred from the data.
- **Whether the 1% disagreement between visit specialty and provider specialty** reflects entry errors or genuine cross-cover visits (F-05).
- **Whether the cross-specialty department moves are real** (for example Psychiatry → Obstetrics) or assignment errors (F-06).
- **Whether multi-day "emergency" visits are patients held in the emergency department or mislabelled admissions** (F-12).
- **What sex codes `1` and `2` mean** in the source system (F-15).
- **Whether insurers pay agreed rates**, which would explain "paid" bills below the charge, and **what finance counts as revenue** (F-11).
- **How many of the 1,645 "born after registration" patients are genuine antenatal registrations.**
- **39 missing encounter IDs within the normal range** (1,000,001–1,138,727 leaves room for 138,727 IDs, but there are 138,688 encounters), and **why the highest encounter IDs carry no diagnoses or procedures.**
