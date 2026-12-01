-- Referential integrity: do the 10 implied (unenforced) relationships actually hold in the data?
-- For each child column we count:
--   total_rows   rows in the child table
--   null_refs    rows where the reference is empty (not an orphan, but a gap)
--   orphan_refs  rows pointing to an ID that does not exist in the parent table
--   orphan_pct   orphans as a % of total rows
-- NOT EXISTS (an "anti-join") finds child rows with no matching parent.
--
-- Result (sample data, 2026-12-01):
--   encounters.patient_id   95 orphans  (0.07%)
--   encounters.provider_id  240 orphans (0.17%)
--   encounters.department_id 57,434 NULL (41.4%), 0 orphans  -> expected: column added mid-window
--   billing.encounter_id    311 orphans (0.23%)
--   all other relationships: 0 nulls, 0 orphans

SET search_path TO clinical;

WITH checks AS (
    SELECT 'encounters.patient_id -> patients'       AS relationship, count(*) AS total_rows,
           count(*) FILTER (WHERE e.patient_id IS NULL) AS null_refs,
           count(*) FILTER (WHERE e.patient_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM patients p WHERE p.patient_id = e.patient_id)) AS orphan_refs
    FROM encounters e
  UNION ALL
    SELECT 'encounters.provider_id -> providers', count(*),
           count(*) FILTER (WHERE e.provider_id IS NULL),
           count(*) FILTER (WHERE e.provider_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM providers p WHERE p.provider_id = e.provider_id))
    FROM encounters e
  UNION ALL
    SELECT 'encounters.department_id -> departments', count(*),
           count(*) FILTER (WHERE e.department_id IS NULL),
           count(*) FILTER (WHERE e.department_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM departments d WHERE d.department_id = e.department_id))
    FROM encounters e
  UNION ALL
    SELECT 'encounters.specialty_id -> specialties', count(*),
           count(*) FILTER (WHERE e.specialty_id IS NULL),
           count(*) FILTER (WHERE e.specialty_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM specialties s WHERE s.specialty_id = e.specialty_id))
    FROM encounters e
  UNION ALL
    SELECT 'providers.specialty_id -> specialties', count(*),
           count(*) FILTER (WHERE pr.specialty_id IS NULL),
           count(*) FILTER (WHERE pr.specialty_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM specialties s WHERE s.specialty_id = pr.specialty_id))
    FROM providers pr
  UNION ALL
    SELECT 'providers.department_id -> departments', count(*),
           count(*) FILTER (WHERE pr.department_id IS NULL),
           count(*) FILTER (WHERE pr.department_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM departments d WHERE d.department_id = pr.department_id))
    FROM providers pr
  UNION ALL
    SELECT 'diagnoses.encounter_id -> encounters', count(*),
           count(*) FILTER (WHERE dx.encounter_id IS NULL),
           count(*) FILTER (WHERE dx.encounter_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM encounters e WHERE e.encounter_id = dx.encounter_id))
    FROM diagnoses dx
  UNION ALL
    SELECT 'procedures.encounter_id -> encounters', count(*),
           count(*) FILTER (WHERE px.encounter_id IS NULL),
           count(*) FILTER (WHERE px.encounter_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM encounters e WHERE e.encounter_id = px.encounter_id))
    FROM procedures px
  UNION ALL
    SELECT 'procedures.provider_id -> providers', count(*),
           count(*) FILTER (WHERE px.provider_id IS NULL),
           count(*) FILTER (WHERE px.provider_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM providers p WHERE p.provider_id = px.provider_id))
    FROM procedures px
  UNION ALL
    SELECT 'billing.encounter_id -> encounters', count(*),
           count(*) FILTER (WHERE b.encounter_id IS NULL),
           count(*) FILTER (WHERE b.encounter_id IS NOT NULL
                            AND NOT EXISTS (SELECT 1 FROM encounters e WHERE e.encounter_id = b.encounter_id))
    FROM billing b
)
SELECT relationship,
       total_rows,
       null_refs,
       orphan_refs,
       round(100.0 * orphan_refs / NULLIF(total_rows, 0), 2) AS orphan_pct
FROM   checks;
