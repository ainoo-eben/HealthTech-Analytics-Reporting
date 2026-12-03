# NoSQL memo: which workloads suit a document or key-value store, and why the four reports stay relational

**To:** Dr. Efua Mensah and the clinical informatics team
**From:** Ainoo Ebenezer, Data Engineer
**Date:** 2026-12-03
**Re:** The team's debate about moving to MongoDB (and the alternative of adding indexes)

## Short answer

Moving to a document database would not fix any of the problems we found, and it would make the four leadership questions **harder** to answer correctly. Some workloads at HealthTech do suit a document or key-value model, and they are listed below. Today they can be served inside PostgreSQL, which already stores JSON documents natively, so they respect the "no new products this year" constraint.

## How the two models differ, in one paragraph

A **document store** keeps everything about one thing together, for example one patient and all their visits, diagnoses and bills, as one nested record. Reading or writing **that one thing** is very fast, and the record's shape can vary. A **key-value store** is the simplest case: give it a key, get back a value. A **relational database** keeps each kind of fact in its own table and joins them when asked. That makes it good at questions that cut **across** all the records ("every visit, grouped by specialty and month"), and at enforcing rules between them.

## Workloads that suit a document or key-value model

| Workload | Why it fits | Fits our constraints how |
|---|---|---|
| **One patient's timeline** for a clinician or care coordinator (all visits, diagnoses, procedures and bills of one person) | Always read by one key (the patient). Naturally nested. Read far more often than changed | A JSON summary per patient, built in the reporting refresh and stored in a PostgreSQL `jsonb` column |
| **Cached dashboard responses** (the exact answer a dashboard tile shows, keyed by report + filters) | Pure key-value lookup. Rebuilt on a schedule | A key → JSON table. Only worth it if the pre-computed summaries (about 5 ms) ever become a bottleneck, which they are not |
| **Incoming messages from other systems** (lab results, device feeds, interoperability messages such as HL7 FHIR resources, which are JSON) | Shapes vary by sender and version. Stored whole, processed later | Land them as JSON in a staging table; extract the fields reports need into relational tables |
| **Audit and event logs** (who viewed which report, refresh events) | Append-only, varied detail per event, read by time or key | JSON detail columns on a log table (the layer's `ops.refresh_log` already stores row counts as JSON) |

## Why Q1–Q4 stay relational

1. **They are questions across every record, not about one record.** Q1, Q3 and Q4 group *all* visits or bills by specialty and month, and Q2 pairs diagnoses with procedures across *all* visits. A store organised around one patient per document has to open every document to answer them. That is the same "read everything" pattern that made the clinical database slow (1.7–10.5 s at 3× growth).
2. **They depend on relationships.**
   - Q2 is a many-to-many between diagnoses and procedures, through the visit.
   - Q3 links a discharge to a **different** later visit by the same person: a comparison between records, not within one.
   - Reports about the past need the provider's department **as it was on the visit date**, which is a date-range join to provider history.

   Document stores handle such joins poorly or not at all, so the logic moves into application code.
3. **The root cause of our data problems was missing rules** (F-01: no foreign keys, no uniqueness, no checks). This produced duplicate bills, orphan visits and two code formats. A schema-less store removes rules rather than adding them. The reporting layer goes the other way: keys and constraints on every table, and 17 checks on every refresh.
4. **The relational layer already meets the target.** All four questions answer in 3–5 ms at today's size and at 3× growth (`docs/measurement_report.md`). There is no performance gap left for a new database to close.
5. **The constraint.** "Everything runs on PostgreSQL and stays there: no new products this year." A migration would also mean rewriting the clinical system's data access, which is a patient-safety risk with no benefit to these reports.

## On the other proposal: indexes on the clinical database

Indexes help find **a few** rows quickly. These reports summarise **all** rows, so Postgres reads everything regardless; the query plans show the time goes into sorting and grouping, not into finding rows. Indexes would also slow every insert the bedside systems make, and they would mean changing the database leadership said must not be touched. See ADR-005, Alternative A.

## Recommendation

- Keep the four reports, and any new cross-patient analysis, on the relational reporting layer.
- If a **patient timeline** view is needed, add it as a JSON summary per patient in the reporting database, built in the same nightly refresh. That is a document workload served without a new product.
- Revisit a dedicated document store only if HealthTech starts ingesting high volumes of variable-shape messages from many outside systems, and only after this year's constraint lifts.
