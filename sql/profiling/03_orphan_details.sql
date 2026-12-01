-- Referential integrity, follow-up 1: what do the orphan records look like?
-- Goal: decide whether they are errors, and how much they affect Q1-Q4,
-- before deciding what to do with them.
--
-- Result (sample data, 2026-12-01):
--   missing patients : 95 rows / 92 ids, range 999000-999996 (real: 700001-740520)
--   missing providers: 240 rows / 218 ids, range 9001-9995  (real: 3001-3318)
--   orphan bills     : 311 rows / 309 ids, range 2000451-2099463 (real: 1000001-1138727)
--   all spread across 2024-09 .. 2026-08 (no time clustering)
--   orphan bills: 636,177.56 charged (0.24% of charges), 0.00 paid
--   => separate ID blocks, not deletions or typos; source system unverified

SET search_path TO clinical;

-- 1. Encounters whose patient does not exist
--    Are the missing IDs inside or outside the normal patient ID range? Clustered in time?
SELECT 'encounter -> missing patient'                     AS orphan_set,
       count(*)                                           AS orphan_rows,
       count(DISTINCT e.patient_id)                       AS distinct_missing_ids,
       min(e.patient_id)                                  AS min_missing_id,
       max(e.patient_id)                                  AS max_missing_id,
       (SELECT min(patient_id) FROM patients)             AS parent_min_id,
       (SELECT max(patient_id) FROM patients)             AS parent_max_id,
       min(e.admission_date)                              AS first_date,
       max(e.admission_date)                              AS last_date
FROM   encounters e
WHERE  NOT EXISTS (SELECT 1 FROM patients p WHERE p.patient_id = e.patient_id)

UNION ALL

-- 2. Encounters whose provider does not exist
SELECT 'encounter -> missing provider',
       count(*),
       count(DISTINCT e.provider_id),
       min(e.provider_id),
       max(e.provider_id),
       (SELECT min(provider_id) FROM providers),
       (SELECT max(provider_id) FROM providers),
       min(e.admission_date),
       max(e.admission_date)
FROM   encounters e
WHERE  NOT EXISTS (SELECT 1 FROM providers p WHERE p.provider_id = e.provider_id)

UNION ALL

-- 3. Bills whose encounter does not exist
SELECT 'billing -> missing encounter',
       count(*),
       count(DISTINCT b.encounter_id),
       min(b.encounter_id),
       max(b.encounter_id),
       (SELECT min(encounter_id) FROM encounters),
       (SELECT max(encounter_id) FROM encounters),
       min(b.billed_at),
       max(b.billed_at)
FROM   billing b
WHERE  NOT EXISTS (SELECT 1 FROM encounters e WHERE e.encounter_id = b.encounter_id);

-- 4. How much money sits on orphan bills, compared with all bills?
SELECT count(*)                                                   AS all_bills,
       count(*) FILTER (WHERE e.encounter_id IS NULL)             AS orphan_bills,
       sum(b.charge_amount)                                       AS total_charged,
       sum(b.charge_amount) FILTER (WHERE e.encounter_id IS NULL) AS orphan_charged,
       round(100.0 * sum(b.charge_amount) FILTER (WHERE e.encounter_id IS NULL)
             / sum(b.charge_amount), 2)                           AS orphan_charged_pct,
       sum(b.paid_amount)                                         AS total_paid,
       sum(b.paid_amount) FILTER (WHERE e.encounter_id IS NULL)   AS orphan_paid
FROM   billing b
LEFT   JOIN encounters e ON e.encounter_id = b.encounter_id;
