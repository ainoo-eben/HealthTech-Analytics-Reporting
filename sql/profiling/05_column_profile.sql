-- Column profile: for every column of every clinical table,
-- count nulls, distinct values, and the min / max value.
--
-- Technique: to_jsonb(row) turns each row into {"column": value, ...};
-- jsonb_each_text() then splits it into one (column, value) pair per row.
-- That lets one generic query profile every column without listing them by hand.
--
-- Caveat: values are compared as TEXT, so min/max are alphabetical.
-- That is correct for dates (ISO format YYYY-MM-DD) and text, but NOT for numbers
-- (e.g. '9' > '10'). Numeric ranges are checked separately where they matter.
-- Empty strings ('') are counted separately from NULLs: they are different problems.
--
-- Result highlights (sample data, 2026-12-01; 50 columns):
--   diagnoses.icd10_code      37 distinct codes vs 20 descriptions (e.g. 'Z3800')  -> coding variants
--   patients.sex              9 distinct values incl. '1', 'U'; 3,372 NULL (8.3%)
--   patients.date_of_birth    min 1860-02-19, max 2027-09-28 (future)
--   patients names            case / trailing-space variants ('ZUWERA', 'Yeboah ')
--   encounters.discharge_date 565 NULL (0.4%); min 2024-08-31 < min admission 2024-09-01
--   procedures.performed_at   max 2026-09-21, after the window end (2026-08-31)
--   billing.encounter_id      136,191 distinct for 136,612 bills -> 421 extra bills
--   diagnoses/procedures      max encounter_id 1,136,302 vs encounters max 1,138,727 (coding lag?)
--   providers.full_name       259 distinct names for 318 providers; npi is unique (318)
--   clean: visit_type (3 values), specialty_id, admission/billed/diagnosed dates within 2024-09-01..2026-08-31

SET search_path TO clinical;

WITH pairs AS (
              SELECT 'specialties' AS table_name, kv.key, kv.value FROM specialties t, jsonb_each_text(to_jsonb(t)) kv
    UNION ALL SELECT 'departments', kv.key, kv.value FROM departments t, jsonb_each_text(to_jsonb(t)) kv
    UNION ALL SELECT 'providers',   kv.key, kv.value FROM providers   t, jsonb_each_text(to_jsonb(t)) kv
    UNION ALL SELECT 'patients',    kv.key, kv.value FROM patients    t, jsonb_each_text(to_jsonb(t)) kv
    UNION ALL SELECT 'encounters',  kv.key, kv.value FROM encounters  t, jsonb_each_text(to_jsonb(t)) kv
    UNION ALL SELECT 'diagnoses',   kv.key, kv.value FROM diagnoses   t, jsonb_each_text(to_jsonb(t)) kv
    UNION ALL SELECT 'procedures',  kv.key, kv.value FROM procedures  t, jsonb_each_text(to_jsonb(t)) kv
    UNION ALL SELECT 'billing',     kv.key, kv.value FROM billing     t, jsonb_each_text(to_jsonb(t)) kv
)
SELECT table_name,
       key                                                        AS column_name,
       count(*)                                                   AS total_rows,
       count(*) FILTER (WHERE value IS NULL)                      AS nulls,
       round(100.0 * count(*) FILTER (WHERE value IS NULL) / count(*), 1) AS null_pct,
       count(*) FILTER (WHERE value IS NOT NULL AND btrim(value) = '') AS blanks,
       count(DISTINCT value)                                      AS distinct_values,
       left(min(value), 30)                                       AS min_value,
       left(max(value), 30)                                       AS max_value
FROM   pairs
GROUP  BY table_name, key
ORDER  BY table_name, key;
