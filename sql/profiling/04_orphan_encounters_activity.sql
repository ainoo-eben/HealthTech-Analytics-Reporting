-- Referential integrity, follow-up 2: are encounters with a missing patient / provider real activity?
-- Evidence of a real visit = it has diagnoses, procedures, and bills that were paid.
-- Evidence of test/placeholder data = no clinical detail, nothing paid.
--
-- Context (from 03_orphan_details.sql, 2026-12-01): orphan IDs sit in separate
-- number blocks (patients 999xxx, providers 9xxx, encounters 2xxxxxx), and the
-- 311 orphan bills have paid_amount = 0.00 in total.

SET search_path TO clinical;

WITH flagged AS (
    SELECT e.encounter_id,
           e.visit_type,
           NOT EXISTS (SELECT 1 FROM patients  p WHERE p.patient_id  = e.patient_id)  AS missing_patient,
           NOT EXISTS (SELECT 1 FROM providers p WHERE p.provider_id = e.provider_id) AS missing_provider
    FROM   encounters e
),
groups AS (
    SELECT encounter_id,
           visit_type,
           CASE
             WHEN missing_patient AND missing_provider THEN 'missing patient AND provider'
             WHEN missing_patient                      THEN 'missing patient only'
             WHEN missing_provider                     THEN 'missing provider only'
             ELSE                                           'linked (normal)'
           END AS encounter_group
    FROM flagged
)
SELECT g.encounter_group,
       count(*)                                                                    AS encounters,
       round(100.0 * count(*) FILTER (WHERE EXISTS (SELECT 1 FROM diagnoses  d WHERE d.encounter_id = g.encounter_id)) / count(*), 1) AS pct_with_diagnosis,
       round(100.0 * count(*) FILTER (WHERE EXISTS (SELECT 1 FROM procedures x WHERE x.encounter_id = g.encounter_id)) / count(*), 1) AS pct_with_procedure,
       round(100.0 * count(*) FILTER (WHERE EXISTS (SELECT 1 FROM billing    b WHERE b.encounter_id = g.encounter_id)) / count(*), 1) AS pct_with_bill,
       (SELECT sum(b.charge_amount) FROM billing b JOIN groups g2 ON g2.encounter_id = b.encounter_id
         WHERE g2.encounter_group = g.encounter_group)                             AS charged,
       (SELECT sum(b.paid_amount)   FROM billing b JOIN groups g2 ON g2.encounter_id = b.encounter_id
         WHERE g2.encounter_group = g.encounter_group)                             AS paid
FROM   groups g
GROUP  BY g.encounter_group
ORDER  BY encounters;
