# ADR-004: Link diagnoses and procedures to the encounter through two bridge tables, and pair them only within the same encounter

- **Status:** Accepted
- **Date:** 2026-12-03
- **Decision owner:** Ainoo Ebenezer (Data Engineer)

## Context

Q2 asks which conditions and treatments go together. An encounter has many diagnoses (1.8 on average) and many procedures (0.9), and the source has **no link between a specific diagnosis and a specific procedure**. Both only point to the encounter.

Three data problems sit on top of this many-to-many relationship:
- 17 of 20 diagnoses appear under two code formats (`R07.9` and `R079`), and 2,100 encounters record the same diagnosis twice (F-08);
- 1,515 encounters have more than one "primary" diagnosis (F-14);
- 262 encounters are duplicates (F-09).

The baseline query returned **555 combinations where only 300 exist**. The top pair was split into 6,272 and 204 visits.

- (+) **Assumptions:**

| Assumption | Verified? | How |
|---|---|---|
| A "combination" means a diagnosis and a procedure recorded on the same encounter | Partly | The only pairing the data supports. Stated as the definition. Not confirmed with the client |
| `R079` and `R07.9` are the same diagnosis | Yes | Each pair has exactly one description. Dotted form is the ICD-10 standard |
| Procedure codes need no cleaning | Yes | 15 codes, 15 descriptions, one-to-one (F-08) |

## Decision

I model the relationship with two bridge tables:
- `rpt.bridge_encounter_diagnosis`: one row per encounter per **normalised** ICD-10 code. The code is converted to the dotted form, a diagnosis recorded twice becomes one row, and `source_rows` keeps the original count.
- `rpt.bridge_encounter_procedure`: one row per encounter per procedure code.

A combination is counted **once per encounter**. The pairs are pre-computed into `rpt.agg_diagnosis_procedure` (ADR-005). No finer diagnosis-to-procedure link is invented.

## Alternatives considered

### Alternative A: Primary diagnosis only

- **How it would work:** Pair each procedure with the encounter's primary diagnosis.
- **Why it is attractive:** One diagnosis per visit, so there is no many-to-many.
- **Why rejected:** 1,515 encounters have 2–3 "primary" diagnoses (F-14), so the premise is false in this data. It would also discard every secondary condition (for example, hypertension recorded alongside a heart procedure).

### Alternative B: Store every diagnosis × procedure row (a pair fact table)

- **How it would work:** Materialise every pair of every encounter as a row.
- **Why it is attractive:** Pairs can then be filtered by any visit attribute without joins.
- **Why rejected:** At 3× scale that is about 2.8 million rows, the same volume that made the baseline slow, to answer a question with 300 rows. If filtering by visit attributes is ever needed, the bridges give it from the encounter key.

### Alternative C: Keep raw codes and fix the formats at query time

- **How it would work:** Leave the codes as entered, and strip dots in each query.
- **Why it is attractive:** No transformation in the load.
- **Why rejected:** Every query writer would have to remember the rule, and the double-recorded diagnoses would still count twice unless each query also de-duplicates. The rule belongs in the layer, once.

### Alternative D: Infer which procedure treats which diagnosis

- **How it would work:** Use clinical rules or dates to pair diagnosis and procedure more precisely.
- **Why it is attractive:** A more meaningful "treatment for condition" answer.
- **Why rejected:** The source has no such link. Any rule would be invented and could not be checked.

## Consequences

- **What this buys:** Each real combination appears once (300, not 555), and counts are no longer split: the top pair is 6,476 visits at 4×, which is 6,272 + 204. The bridges also allow diagnosis-only or procedure-only questions.
- **What this costs:** Two extra tables (about 1M and 0.5M rows at 4×). The code normalisation runs on every refresh.
- **What it costs the client if I am wrong:** If the client means "procedure performed **for** this diagnosis", same-visit pairing overstates links between unrelated conditions and treatments on busy visits. The memo states the definition.
- **What would make me revisit this:** A source field linking procedures to diagnoses, or a clinical definition of a "combination" from Dr. Mensah's team.

## What this survives

- (+) **Evidence / tests run:**
  - Sample reconciliation:
    - 255,612 diagnosis rows = 255,610 linked to real encounters + 2 on duplicate encounters;
    - those 255,610 became 253,510 links after merging the **2,100** double-recorded diagnoses (exactly F-08);
    - 126,377 procedure rows, all linked.
  - Pairs: 555 in the baseline, 300 in the layer, at every scale.
  - Q2 answers in 3–5 ms at 4× and 12×, against 3.34 s and 10.51 s on the source.
- (+) **Challenges it withstands:**
  - **A new code format arriving:** any code without a dot is normalised. The `undotted_icd10_pct` check warns if the share of undotted codes rises above twice its baseline.
  - **3× growth:** bridges grow linearly, and the summary stays at 300 rows.
