# Data findings — HealthTech Analytics

> **Status: in progress.** Covers the schema constraint check, referential integrity, column profile, value distributions, time logic, duplicates and amount checks on the sample extract.
> Still to come: provider department history, specialty consistency (encounter vs provider), coding lag on recent encounters, and revenue quantified under each candidate definition. The risk ranking will be revisited as findings are added.

> Author: Ainoo Ebenezer (Data Engineer)

> Last updated: 2026-12-02

## Summary

The clinical extract loads without a single rejected row, but **"loads cleanly" is not the same as "is clean."** The database enforces nothing beyond row IDs (F-01), and the data shows the consequences:

- **The readmission number is the most exposed.** The system's own "patient died" flag is contradicted by a later visit 73% of the time (F-02). Visit dates contain negative stays, encounters never closed and overlapping visits (F-03). Duplicate patient registrations hide readmissions under a second ID (F-04).
- **Revenue is overstated by duplicate bills.** 420 bills are exact copies ($873k charged, $597k paid) (F-05). Separately, 311 bills belong to no visit at all and were never paid (F-08). The payment status field does not mean what its labels suggest (F-09).
- **The "conditions and treatments that go together" ranking is distorted.** The same diagnosis is stored under two code formats, and 2,100 visits carry the same diagnosis twice (F-06).
- **Visit volumes include duplicates** (262 duplicate encounters, F-07) and a questionable visit type: most "emergency" visits last several days (F-10).

**The readmission definition matters as much as the data.** An early rough count shows that "any visit within 30 days of any discharge" (the brief's wording) gives about **24%**, while "inpatient discharge followed by an inpatient admission" gives about **7%**. This will be worked through properly in the readmission analysis. The data covers **September 2024 to August 2026**.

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

Ranking rule: how much the problem can move a number leadership acts on (readmission carries a financial penalty, so it weighs most), multiplied by how silently it does so, adjusted for how confident the evidence is.

### F-01: The clinical database enforces no relationships or business rules — Severity: High (root cause)

- **What it is:** The only constraints in the `clinical` schema are the 8 primary keys. There are no foreign keys on the 10 columns that link the tables (for example encounter → patient, bill → encounter), no `UNIQUE` rule on any business field, no `NOT NULL` apart from the keys, and no `CHECK` rules on values or dates.
- **How I detected it:** I queried Postgres's own catalog (`pg_constraint`) rather than trusting the comments in `schema.sql`. The result was 8 rows, all of type `p` (primary key). See `sql/profiling/01_declared_constraints.sql`. I inferred the 10 relationships from the `_id` column names and confirmed them against the schema comments and business meaning. `departments.hospital_id` is excluded because there is no hospitals table.
- **Scale:** All 8 tables.
- **Effect on the client's number:** This rule doesn't change a number by itself. It is **why** every finding below can exist.
- **What I did about it:** I treat no relationship or rule as guaranteed, and I test each one in the data. Planned for the reporting layer: enforce keys and constraints there, without touching the clinical source.
- **Residual risk:** New kinds of bad data can enter the source at any time. The reporting load needs checks on every refresh, not just a one-off clean-up.

### F-02: The "patient died" discharge flag is contradicted by later visits 73% of the time — Severity: High

- **What it is:** 2,690 encounters have `discharge_disposition = 'expired'` (the patient died). For **1,970 of them (73%)**, the same patient has a later visit.
- **How I detected it:** For each patient, I ordered the visits by admission date and used a window function (`LEAD`) to look at the next visit after each discharge. See `sql/profiling/07_time_logic.sql`.
- **Scale:** 1,970 encounters out of 2,690 "expired" discharges.
- **Effect on the client's number:** Readmission logic should exclude patients who died, since they cannot be readmitted. The system also records `planned_readmission` (4,961 encounters), which should be excluded from a readmission penalty measure. **Because the death flag is wrong this often, neither disposition value can be trusted without clinical review.** Using them would change the readmission rate in a direction we cannot validate. Ignoring them leaves the known holes in the definition open.
- **What I did about it:** Planned: report readmission both with and without disposition-based exclusions, stating the difference and why. The flag itself is left as recorded.
- **Residual risk:** Either the disposition is mis-recorded, or patient IDs are reused or merged (which links to F-04). The data cannot tell which.

### F-03: Visit timelines contain impossible and incomplete dates — Severity: High

- **What it is:**
  - **180 encounters are discharged before they were admitted** (37 emergency, 41 inpatient, 102 outpatient), by up to 4 days.
  - **450 inpatient encounters have no discharge date**, with admissions spread from 2024-09-01 to 2026-08-31, so many were never closed.
  - **1,439 encounters overlap** the same patient's next admission (the next admission starts before this discharge).
- **How I detected it:** Length-of-stay checks by visit type and next-visit comparisons per patient. See `sql/profiling/07_time_logic.sql`.
- **Scale:** Up to 2,069 encounters (1.5%; the three groups may overlap), concentrated in inpatient and emergency visits, which are the visits readmission depends on.
- **Effect on the client's number:** Readmission is measured from discharge to the next admission. Negative stays and overlaps produce negative gaps. Open encounters can never start a readmission window, so their readmissions are silently missed. Each needs an explicit rule, or the rate depends on accidents of query logic.
- **What I did about it:** Planned: flag these encounters in the reporting layer and state the rule applied to each in the readmission definition.
- **Residual risk:** Some overlaps may be legitimate transfers between departments or hospitals. They cannot be separated from duplicate records without more information.

### F-04: About 460 patients are registered more than once — Severity: High

- **What it is:** 462 groups of patients share the same name (ignoring capitals and spaces) and date of birth under different IDs. That is 925 IDs where there should be 462, so **463 extra IDs**, with at most 3 IDs per person. Names also show case and spacing variants (`ZUWERA`, `Yeboah `).
- **How I detected it:** Grouped patients on normalised first name, last name and date of birth. See `sql/profiling/08_duplicates.sql`. **Why these are not chance:** with 2,800 name combinations and about 34,000 possible birth dates, random coincidences would produce about 8–9 matching pairs among 40,520 patients. We see 462, about 50 times more.
- **Scale:** 463 extra IDs (about 1.1% of the 40,506 patients who have visits).
- **Effect on the client's number:** Distinct patient counts (Q1) are overstated by up to about 1.1%. More importantly, **a readmission is missed when the return visit is recorded under the person's other ID**, so the readmission rate (Q3) is understated, in the direction that matters for the penalty.
- **What I did about it:** Planned: build a patient-matching key in the reporting layer, keep the original IDs, and report readmission with and without matched identities.
- **Residual risk:** Name plus date of birth is a heuristic. A small number of matches will be different people, and duplicates with a typo in the birth date are not caught.

### F-05: 420 bills are exact duplicates ($873k charged, $597k paid) — Severity: Medium–High

- **What it is:** 421 encounters have two bills, and in **420 of them the two bills are identical**: same encounter, amount, date and payer. Every other encounter has exactly one bill.
- **How I detected it:** Counted bills per encounter, then compared amount, date and payer within each encounter. See `sql/profiling/08_duplicates.sql`.
- **Scale:** 420 extra bills. **$872,820.60 charged and $596,784.22 paid (0.33% of each total).**
- **Effect on the client's number:** Revenue by specialty (Q4) is overstated by these amounts if every bill is summed. This is the largest money effect found so far.
- **What I did about it:** Planned: keep one copy per duplicate set in the reporting layer, keep the removed copies traceable, and show the effect in the reconciliation.
- **Residual risk:** If any "duplicate" is a genuine second charge of the same amount on the same day, it would be wrongly removed. The pattern (always exactly 2, always identical) makes this unlikely.

### F-06: The same diagnosis is stored under two code formats, and 2,100 visits carry it twice — Severity: Medium

- **What it is:** There are 37 distinct ICD-10 codes for only 20 diagnoses. **17 of the 20 appear both with and without the dot** (`R07.9` and `R079`, `Z38.00` and `Z3800`). Each pair has exactly one description. **2,100 encounters record the same diagnosis twice**, once in each format.
- **How I detected it:** Compared codes with descriptions, then grouped diagnoses per encounter after removing the dot. See `sql/profiling/06_value_distributions.sql` and `08_duplicates.sql`.
- **Scale:** 17 of 20 diagnoses affected. 2,100 duplicate diagnosis rows.
- **Effect on the client's number:** For "which conditions and treatments go together" (Q2), every combination is **split across two codes**, so counts are understated and the ranking can come out wrong. The 2,100 double-recorded visits **count their combinations twice**.
- **What I did about it:** Planned: normalise codes to the standard dotted form (a deterministic mapping, high confidence, since each pair shares one description) and keep one row per diagnosis per encounter.
- **Residual risk:** Low. Procedure (CPT) codes were checked and are clean: 15 codes, 15 descriptions, one-to-one.

### F-07: 262 encounters are duplicates — Severity: Medium

- **What it is:** 262 pairs of encounters have the same patient, provider, visit type and admission date under different IDs.
- **How I detected it:** Grouped encounters on those four fields. See `sql/profiling/08_duplicates.sql`.
- **Scale:** 262 extra encounters (0.19%).
- **Effect on the client's number:** Each adds a fake visit to volumes (Q1) and a **fake same-day readmission** (a gap of 0 days) to Q3. Some of the overlaps in F-03 are likely these duplicates.
- **What I did about it:** Planned: flag them and count each duplicate pair once.
- **Residual risk:** Two genuine visits to the same provider on the same day are possible but rare.

### F-08: 311 bills belong to encounters that do not exist ($636k charged, $0 paid) — Severity: Medium

- **What it is:** 311 billing rows (0.23%) reference 309 encounter IDs that are not in the encounters table. All fall in the range 2,000,451–2,099,463, while real encounter IDs run from 1,000,001 to 1,138,727. They are spread across the whole period.
- **How I detected it:** An anti-join (`NOT EXISTS`) from billing to encounters, then profiling of ID ranges, dates and amounts. See `sql/profiling/02_implied_relationships.sql` and `03_orphan_details.sql`.
- **Scale:** **$636,177.56 charged (0.24% of all charges). $0.00 paid**, compared with 69.4% paid on normal bills.
- **Effect on the client's number:** These bills have no visit, so no specialty, and a plain join drops them silently. If revenue means amounts charged, specialty totals understate charges by 0.24%. If revenue means amounts paid, the effect is zero.
- **What I did about it:** Planned: keep them as an explicit "Unattributed" line so reporting totals reconcile to the source.
- **Residual risk:** If they are real activity recorded in another system, revenue attribution is incomplete.

### F-09: Payment status labels do not match the amounts, and some amounts are anomalous — Severity: Medium

- **What it is:**
  - **82% of "outstanding" bills already have a payment** (22,583 of 27,444), which overlaps with "partially paid".
  - **About 1 bill in 5 is "written off"** (19.8%).
  - Charges range from **−$23,317.01 to $49,438.13**, against a typical range of about $100–$10,000. **141 charges are zero or negative**, and **577 bills are paid more than was charged**.
- **How I detected it:** Value distributions and typed amount checks. See `sql/profiling/06_value_distributions.sql` and `08_duplicates.sql`. (The text-based minimum and maximum in the column profile showed $100–$9,999, which was wrong. This is why amounts were rechecked as numbers.)
- **Scale:** Status semantics affect all 136,612 bills. 718 bills have anomalous amounts.
- **Effect on the client's number:** Revenue cannot be defined from `payment_status`. "Revenue" could mean amounts charged, amounts paid, or charges minus write-offs, and these give different totals. Negative charges and overpayments shift totals in either direction.
- **What I did about it:** Planned: define revenue from the amounts, not the status (working assumption: **amount paid**, with charges shown alongside), quantify all three definitions, and investigate the negative charges (refunds or errors).
- **Residual risk:** Without the finance team's definitions, the choice of revenue measure is a judgement and will be stated as such.

### F-10: Most "emergency" visits last several days — Severity: Medium (unverified)

- **What it is:** 23,128 of 28,542 emergency visits (81%) span more than one day, with an average stay of 2.89 days (up to 25). That is almost identical to inpatient visits (2.86 days). Emergency visits normally last hours.
- **How I detected it:** Length of stay by visit type. See `sql/profiling/07_time_logic.sql`.
- **Scale:** 23,128 encounters.
- **Effect on the client's number:** If these are really admissions recorded as "emergency", the visit-type split in Q1 is wrong, and Q3 may under-count readmissions if only inpatient visits are treated as admissions.
- **What I did about it:** Nothing changed. The visit type is reported as recorded, and the question goes to Dr. Mensah's team.
- **Residual risk:** It may be legitimate: patients held in the emergency department awaiting a bed. The data cannot distinguish the two.

### F-11: 335 encounters point to a patient or provider record that does not exist — Severity: Low–Medium

- **What it is:** 95 encounters (92 distinct IDs, range 999,000–999,996) reference missing patients, where real IDs run from 700,001 to 740,520. 240 encounters (218 distinct IDs, range 9,001–9,995) reference missing providers, where real IDs run from 3,001 to 3,318. No encounter has both problems.
- **How I detected it:** Anti-joins, then ID-range profiling, then a comparison with normal encounters. See `sql/profiling/02`, `03` and `04_orphan_encounters_activity.sql`.
- **Scale:** 335 encounters (0.24%), with $539k charged and $382k paid.
- **Effect on the client's number:** These are **real visits**. They match normal encounters on diagnoses (about 98%), procedures (59–60% vs 61%), billing (about 98%) and share paid (65–73% vs 69.4%). A plain join would drop them from Q1 volumes. Readmission still works, because linking visits needs only `patient_id`. The 240 provider-less visits cannot be tied to provider department history.
- **What I did about it:** Planned: keep every one, pointing broken references to an explicit "Unknown patient" / "Unknown provider" row (to be confirmed in an ADR).
- **Residual risk:** Demographics and provider details for these visits cannot be recovered from this data.

### F-12: 1,515 encounters have more than one "primary" diagnosis — Severity: Low–Medium

- **What it is:** 1,513 encounters have 2 primary diagnoses, and 2 have 3. Every encounter that has diagnoses has at least one primary.
- **How I detected it:** Counted primary diagnoses per encounter. See `sql/profiling/08_duplicates.sql`.
- **Scale:** 1,515 encounters (1.1%).
- **Effect on the client's number:** Any analysis based on "the primary diagnosis" (one candidate design for Q2) would count these visits 2–3 times. Some may be caused by the duplicate code formats in F-06.
- **What I did about it:** Planned: input to the design decision on how diagnoses and procedures are related.
- **Residual risk:** Low once the Q2 design is chosen.

### F-13: Sex is coded ten different ways, and two codes are ambiguous — Severity: Low

- **What it is:** Female appears as `F`, `f` or `Female` (13,655 patients). Male appears as `M`, `m` or `Male` (13,378). `1` and `2` (6,712) are ambiguous. `U` or empty means unknown (6,775).
- **How I detected it:** Value distribution. See `sql/profiling/06_value_distributions.sql`.
- **Scale:** All 40,520 patients. 6,712 cannot be mapped with confidence.
- **Effect on the client's number:** None of the four questions uses sex. It matters for demographic reporting and for patient matching.
- **What I did about it:** Planned: map the text variants, and map `1`/`2` to "unknown" unless the source system's convention is confirmed. The international standard says 1 = male, but systems differ.
- **Residual risk:** Low for this engagement.

### F-14: Impossible dates of birth and future-dated procedures — Severity: Low

- **What it is:** Dates of birth range from **1860-02-19** to **2027-09-28** (in the future). **112 procedures are dated after the extract window ended** (latest 2026-09-21), within 159 procedures dated after discharge.
- **How I detected it:** Column profile and date checks. See `sql/profiling/05_column_profile.sql` and `07_time_logic.sql`.
- **Scale:** Procedures: 112. Dates of birth: at least one at each extreme. The count of impossible birth dates is still to be measured.
- **Effect on the client's number:** Low. Q2 combinations do not depend on the procedure date, and none of the four questions uses age.
- **What I did about it:** Planned: flag them. Do not correct dates by guessing.
- **Residual risk:** Low.

## Looked wrong, is not wrong

| Apparent problem | Why it looks wrong | Why it is actually fine |
|---|---|---|
| 57,434 encounters (41.4%) have no `department_id` | A large share of empty values on a key field | The schema documents that the column was **added in a system upgrade partway through the extract window**. Every non-empty value is valid (0 orphans). It is also the **main evidence for recovering provider department history**. Still to check: whether the empty values stop at one cut-over date. |
| 115 emergency encounters have no discharge date | Open encounters look unfinished | All were admitted between 2026-08-09 and 2026-08-31, so they were still in progress when the extract was taken. (Contrast with the inpatient open encounters in F-03, which go back two years.) |
| 314 diagnoses are dated after discharge | Events after the visit ended | Coding is often completed after the patient leaves (for example when lab results arrive). Plausible and expected; low effect. |
| 67% of "paid" bills were paid less than the charge | "Paid" suggests paid in full | Insurers, especially NHIS (about half of all bills), usually pay an agreed rate rather than the full charge. Consistent with normal hospital billing. Not confirmed with the finance team. |
| 318 providers but only 259 distinct names | Looks like duplicate providers | All 318 have a distinct NPI (national provider identifier), so these are different people who share common names. |
| 14 registered patients have no visits | Looks like missing activity | Registration without a visit in the period is normal. |
| Hospital name repeated on every department row | Duplicated data | A normalisation choice in the source (no hospitals table). Not an error, but noted for the reporting design. |
| Orphan rates of only 0.07–0.24% | Small enough to ignore | Not fine to ignore, but kept here as a caution: these rows drop **silently** under a plain join. Small and silent is still a risk. |

## Could not verify

- **Where the orphan IDs come from.** The 999xxx patients, 9xxx providers and 2xxxxxx encounters sit in separate number blocks: a second feeding system, placeholders, or records left out of the extract. **Question for Dr. Mensah's team:** does any system issue IDs in these ranges?
- **Whether the orphan bills and duplicate bills represent real money.** $0 paid on the orphan bills suggests not. The duplicate bills carry $597k "paid", which is almost certainly a duplicated record rather than money received twice. Neither can be confirmed without the finance team.
- **Why 73% of patients recorded as deceased have later visits** (F-02): a wrong disposition, or reused or merged patient IDs.
- **Whether multi-day "emergency" visits are patients held in the emergency department or mislabelled admissions** (F-10).
- **What sex codes `1` and `2` mean** in the source system (F-13).
- **Whether insurers pay agreed rates**, which would explain "paid" bills below the charge.
- **39 missing encounter IDs within the normal range** (1,000,001–1,138,727 leaves room for 138,727 IDs, but there are 138,688 encounters): cancelled or unused IDs, or deleted records.
- **2,806 encounters with no diagnoses**: not yet coded, or never coded. The coding-lag check is still to come.
