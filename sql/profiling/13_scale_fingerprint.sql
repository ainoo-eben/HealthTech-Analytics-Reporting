-- Scale fingerprint: key row and problem counts, to prove the scaled data keeps
-- "the same kinds of problems" at the same rate as the sample.
-- Run on the sample, then on each scaled load, and compare: with scale_up.py most counts
-- should be exactly factor x the sample. Readmission-style counts are expected to RISE faster,
-- because each patient receives more visit histories (denser timelines).
--
-- Result (2026-12-02), sample -> x4 (scale_up.py --factor 4, after the orphan-patient fix):
--   rows: encounters 138,688 -> 554,752 | diagnoses 255,612 -> 1,022,448 | procedures 126,377 -> 505,508
--         billing 136,612 -> 546,448 | patients 40,520 and providers 318 unchanged
--   orphans 95/240/311 -> 380/960/1,244 | duplicate bills 420 -> 1,680 | duplicate diagnoses 2,100 -> 8,400
--   department null 57,434 -> 229,736 | discharge before admission 180 -> 720 | open 565 -> 2,260   (all exactly 4x)
--   duplicate encounters 262 -> 1,051 (4x = 1,048; +3 genuine chance collisions on real patients)
--   visit after expired 1,970 -> 10,015 (5.1x) | next visit within 30 days 33,463 -> 262,418 (7.8x)
--   First version of the method gave 1,336 duplicate encounters: orphan patient IDs were left unchanged,
--   so every copy of an orphan visit duplicated the original. Fixed by offsetting orphan patient IDs.

SET search_path TO clinical;

WITH dup_bills AS (
    SELECT count(*) AS n FROM (
        SELECT row_number() OVER (PARTITION BY encounter_id, charge_amount, billed_at, payer_type ORDER BY billing_id) AS copy_no
        FROM billing) b
    WHERE copy_no > 1
),
dup_enc AS (
    SELECT coalesce(sum(n - 1), 0) AS n FROM (
        SELECT count(*) AS n FROM encounters
        GROUP BY patient_id, provider_id, visit_type, admission_date
        HAVING count(*) > 1) d
),
dup_dx AS (
    SELECT coalesce(sum(n - 1), 0) AS n FROM (
        SELECT count(*) AS n FROM diagnoses
        GROUP BY encounter_id, replace(icd10_code, '.', '')
        HAVING count(*) > 1) d
),
timeline AS (
    SELECT discharge_date, discharge_disposition,
           LEAD(admission_date) OVER (PARTITION BY patient_id ORDER BY admission_date, encounter_id) AS next_admission
    FROM encounters
)
SELECT 'rows: encounters'                    AS metric, (SELECT count(*) FROM encounters)::bigint AS value, 'x factor' AS expected
UNION ALL SELECT 'rows: diagnoses',           (SELECT count(*) FROM diagnoses),  'x factor'
UNION ALL SELECT 'rows: procedures',          (SELECT count(*) FROM procedures), 'x factor'
UNION ALL SELECT 'rows: billing',             (SELECT count(*) FROM billing),    'x factor'
UNION ALL SELECT 'rows: patients',            (SELECT count(*) FROM patients),   'unchanged'
UNION ALL SELECT 'rows: providers',           (SELECT count(*) FROM providers),  'unchanged'
UNION ALL SELECT 'orphan: encounter -> patient',  (SELECT count(*) FROM encounters e WHERE NOT EXISTS (SELECT 1 FROM patients  p WHERE p.patient_id  = e.patient_id)),  'x factor'
UNION ALL SELECT 'orphan: encounter -> provider', (SELECT count(*) FROM encounters e WHERE NOT EXISTS (SELECT 1 FROM providers p WHERE p.provider_id = e.provider_id)), 'x factor'
UNION ALL SELECT 'orphan: bill -> encounter',     (SELECT count(*) FROM billing b    WHERE NOT EXISTS (SELECT 1 FROM encounters e WHERE e.encounter_id = b.encounter_id)), 'x factor'
UNION ALL SELECT 'duplicate bill copies',         (SELECT n FROM dup_bills), 'x factor'
UNION ALL SELECT 'duplicate encounters (extra)',  (SELECT n FROM dup_enc),   'x factor'
UNION ALL SELECT 'duplicate diagnoses (extra)',   (SELECT n FROM dup_dx),    'x factor'
UNION ALL SELECT 'department_id null (pre-upgrade)', (SELECT count(*) FROM encounters WHERE department_id IS NULL), 'x factor'
UNION ALL SELECT 'discharge before admission',    (SELECT count(*) FROM encounters WHERE discharge_date < admission_date), 'x factor'
UNION ALL SELECT 'open encounters (no discharge)', (SELECT count(*) FROM encounters WHERE discharge_date IS NULL), 'x factor'
UNION ALL SELECT 'visit after an expired discharge', (SELECT count(*) FROM timeline WHERE discharge_disposition = 'expired' AND next_admission IS NOT NULL), 'rises (denser timelines)'
UNION ALL SELECT 'next visit within 30 days',      (SELECT count(*) FROM timeline WHERE next_admission - discharge_date BETWEEN 0 AND 30), 'rises (denser timelines)';
