-- Reporting layer: refresh. Run in the REPORTING database, as ONE transaction.
--
-- Normally run by scripts/refresh.py (which also writes ops.refresh_log).
-- By hand:  docker compose exec db psql -U healthtech -d reporting -1 -v ON_ERROR_STOP=1 -f /workspace/sql/reporting/02_refresh.sql
--           (the -1 is required: it wraps the file in one transaction)
--
-- All or nothing: if any step or any blocking data-quality check fails, everything rolls back and
-- the previous refresh's data stays in place. Re-running with an unchanged source gives identical results.
--
-- Load on the clinical database: one read of each table (step 1), in one consistent snapshot.
-- Everything after step 1 runs on the reporting copy only.

SET LOCAL work_mem = '64MB';        -- this session only; the clinical database's settings are untouched

-- =============================================================== 1. staging: one snapshot of the source
TRUNCATE staging.specialties, staging.departments, staging.providers, staging.patients,
         staging.encounters, staging.diagnoses, staging.procedures, staging.billing;

INSERT INTO staging.specialties SELECT * FROM src.specialties;
INSERT INTO staging.departments SELECT * FROM src.departments;
INSERT INTO staging.providers   SELECT * FROM src.providers;
INSERT INTO staging.patients    SELECT * FROM src.patients;
INSERT INTO staging.encounters  SELECT * FROM src.encounters;
INSERT INTO staging.diagnoses   SELECT * FROM src.diagnoses;
INSERT INTO staging.procedures  SELECT * FROM src.procedures;
INSERT INTO staging.billing     SELECT * FROM src.billing;

ANALYZE staging.providers, staging.patients, staging.encounters, staging.diagnoses,
        staging.procedures, staging.billing;

-- =============================================================== 2. dimensions (upsert: keys never change)
INSERT INTO rpt.dim_date
SELECT d::date, date_trunc('month', d)::date, extract(year FROM d), extract(quarter FROM d),
       extract(month FROM d), to_char(d, 'FMMonth')
FROM   generate_series(DATE '2000-01-01', DATE '2035-12-31', INTERVAL '1 day') AS d
ON CONFLICT (date_key) DO NOTHING;

INSERT INTO rpt.dim_specialty VALUES (-1, 'Unknown') ON CONFLICT DO NOTHING;
INSERT INTO rpt.dim_specialty (specialty_key, specialty_name)
SELECT specialty_id, specialty_name FROM staging.specialties
ON CONFLICT (specialty_key) DO UPDATE SET specialty_name = EXCLUDED.specialty_name;

INSERT INTO rpt.dim_department VALUES (-1, 'Unknown', NULL, NULL, -1) ON CONFLICT DO NOTHING;
INSERT INTO rpt.dim_department (department_key, department_name, hospital_id, hospital_name, specialty_key)
SELECT d.department_id, d.department_name, d.hospital_id, d.hospital_name, coalesce(s.specialty_id, -1)
FROM   staging.departments d
LEFT   JOIN staging.specialties s ON s.specialty_name = d.department_name
ON CONFLICT (department_key) DO UPDATE
   SET department_name = EXCLUDED.department_name, hospital_id = EXCLUDED.hospital_id,
       hospital_name = EXCLUDED.hospital_name, specialty_key = EXCLUDED.specialty_key;

-- Patients: matched identity (F-04) = lowest patient_id sharing normalised name + birth date.
INSERT INTO rpt.dim_patient VALUES (-1, -1, 'unknown', NULL, NULL, NULL) ON CONFLICT DO NOTHING;
WITH window_end AS (SELECT max(admission_date) AS d FROM staging.encounters),
p AS (
    SELECT patient_id, date_of_birth, sex, region, registered_at,
           regexp_replace(lower(first_name), '\s', '', 'g') AS fn,
           regexp_replace(lower(last_name),  '\s', '', 'g') AS ln
    FROM   staging.patients
)
INSERT INTO rpt.dim_patient (patient_key, person_key, sex, birth_year, region, registered_at)
SELECT p.patient_id,
       CASE WHEN p.fn IS NULL OR p.ln IS NULL OR p.date_of_birth IS NULL THEN p.patient_id
            ELSE min(p.patient_id) OVER (PARTITION BY p.fn, p.ln, p.date_of_birth) END,
       CASE WHEN upper(btrim(p.sex)) IN ('F', 'FEMALE') THEN 'female'
            WHEN upper(btrim(p.sex)) IN ('M', 'MALE')   THEN 'male'
            ELSE 'unknown' END,                                   -- '1'/'2' unconfirmed (F-15)
       CASE WHEN p.date_of_birth > w.d OR p.date_of_birth < w.d - INTERVAL '120 years' THEN NULL
            ELSE extract(year FROM p.date_of_birth)::int END,     -- impossible births (F-16)
       p.region, p.registered_at
FROM   p CROSS JOIN window_end w
ON CONFLICT (patient_key) DO UPDATE
   SET person_key = EXCLUDED.person_key, sex = EXCLUDED.sex, birth_year = EXCLUDED.birth_year,
       region = EXCLUDED.region, registered_at = EXCLUDED.registered_at;

INSERT INTO rpt.dim_diagnosis (diagnosis_key, icd10_description)
SELECT rpt.normalise_icd10(icd10_code), min(icd10_description)
FROM   staging.diagnoses WHERE icd10_code IS NOT NULL GROUP BY 1
ON CONFLICT (diagnosis_key) DO UPDATE SET icd10_description = EXCLUDED.icd10_description;

INSERT INTO rpt.dim_procedure (procedure_key, cpt_description)
SELECT btrim(cpt_code), min(cpt_description)
FROM   staging.procedures WHERE cpt_code IS NOT NULL GROUP BY 1
ON CONFLICT (procedure_key) DO UPDATE SET cpt_description = EXCLUDED.cpt_description;

-- =============================================================== 3. provider history (SCD type 2, ADR-006)
INSERT INTO rpt.dim_provider (provider_key, provider_id, full_name, department_key, specialty_key,
                              valid_from, valid_to, is_current, change_source, confidence)
OVERRIDING SYSTEM VALUE
VALUES (-1, NULL, 'Unknown provider', -1, -1, DATE '1900-01-01', DATE '9999-12-31', true, 'unknown member', 'n/a')
ON CONFLICT DO NOTHING;

-- 3a. First load only: back-fill history from the departments recorded on visits since the upgrade.
--     A provider seen in a department other than their current one gets an earlier row that ends the
--     day after their last visit there. The earliest row is extended back to 1900: for visits before
--     1 July 2025 it is an ESTIMATE (F-06), which the confidence column says.
WITH first_load AS (SELECT NOT EXISTS (SELECT 1 FROM rpt.dim_provider WHERE provider_key <> -1) AS yes),
seen AS (
    SELECT e.provider_id, e.department_id, max(e.admission_date) AS last_seen
    FROM   staging.encounters e JOIN staging.providers p USING (provider_id)
    WHERE  e.department_id IS NOT NULL AND e.department_id IS DISTINCT FROM p.department_id
    GROUP  BY e.provider_id, e.department_id
),
earlier AS (
    SELECT provider_id, department_id,
           coalesce(lag(last_seen + 1) OVER w, DATE '1900-01-01') AS valid_from,
           last_seen + 1 AS valid_to
    FROM   seen WINDOW w AS (PARTITION BY provider_id ORDER BY last_seen)
),
current_rows AS (
    SELECT p.provider_id, p.department_id,
           coalesce(max(e.valid_to), DATE '1900-01-01') AS valid_from,
           count(e.provider_id) > 0 AS moved
    FROM   staging.providers p LEFT JOIN earlier e USING (provider_id)
    GROUP  BY p.provider_id, p.department_id
),
history AS (
    SELECT provider_id, department_id, valid_from, valid_to, false AS is_current,
           'back-filled from visit departments' AS change_source, 'low' AS confidence
    FROM   earlier
    UNION ALL
    SELECT provider_id, department_id, valid_from, DATE '9999-12-31', true,
           CASE WHEN moved THEN 'back-filled from visit departments' ELSE 'initial load (current department)' END,
           CASE WHEN moved THEN 'low' ELSE 'medium' END
    FROM   current_rows
)
INSERT INTO rpt.dim_provider (provider_id, full_name, npi, active, hired_at, department_key, specialty_key,
                              valid_from, valid_to, is_current, change_source, confidence)
SELECT h.provider_id, p.full_name, p.npi, p.active, p.hired_at,
       coalesce(d.department_key, -1), coalesce(d.specialty_key, -1),
       h.valid_from, h.valid_to, h.is_current, h.change_source, h.confidence
FROM   history h
JOIN   staging.providers p USING (provider_id)
LEFT   JOIN rpt.dim_department d ON d.department_key = h.department_id
WHERE  (SELECT yes FROM first_load);

-- 3b. Every refresh: details that do not need history are overwritten on the current row.
UPDATE rpt.dim_provider d
SET    full_name = p.full_name, npi = p.npi, active = p.active, hired_at = p.hired_at
FROM   staging.providers p
WHERE  d.provider_id = p.provider_id AND d.is_current
  AND  (d.full_name, d.npi, d.active, d.hired_at) IS DISTINCT FROM (p.full_name, p.npi, p.active, p.hired_at);

-- 3c. Every refresh: a department change closes the current row and opens a new one from today.
CREATE TEMP TABLE provider_changes ON COMMIT DROP AS
SELECT d.provider_key, p.provider_id,
       coalesce(nd.department_key, -1) AS new_department_key,
       coalesce(nd.specialty_key, -1)  AS new_specialty_key
FROM   rpt.dim_provider d
JOIN   staging.providers p ON p.provider_id = d.provider_id
LEFT   JOIN rpt.dim_department nd ON nd.department_key = p.department_id
WHERE  d.is_current
  AND  d.department_key IS DISTINCT FROM coalesce(nd.department_key, -1);

UPDATE rpt.dim_provider d
SET    valid_to = current_date, is_current = false
FROM   provider_changes c
WHERE  d.provider_key = c.provider_key;

INSERT INTO rpt.dim_provider (provider_id, full_name, npi, active, hired_at, department_key, specialty_key,
                              valid_from, valid_to, is_current, change_source, confidence)
SELECT p.provider_id, p.full_name, p.npi, p.active, p.hired_at, c.new_department_key, c.new_specialty_key,
       current_date, DATE '9999-12-31', true, 'change detected at refresh', 'high'
FROM   provider_changes c JOIN staging.providers p USING (provider_id);

-- 3d. Every refresh: providers seen for the first time.
INSERT INTO rpt.dim_provider (provider_id, full_name, npi, active, hired_at, department_key, specialty_key,
                              valid_from, valid_to, is_current, change_source, confidence)
SELECT p.provider_id, p.full_name, p.npi, p.active, p.hired_at,
       coalesce(d.department_key, -1), coalesce(d.specialty_key, -1),
       DATE '1900-01-01', DATE '9999-12-31', true, 'new provider at refresh', 'high'
FROM   staging.providers p
LEFT   JOIN rpt.dim_department d ON d.department_key = p.department_id
WHERE  NOT EXISTS (SELECT 1 FROM rpt.dim_provider x WHERE x.provider_id = p.provider_id);

-- =============================================================== 4. facts, bridges and summaries: full rebuild
SELECT ops.set_fact_foreign_keys(false);     -- re-added (and fully validated) in step 5

TRUNCATE rpt.agg_visits_month, rpt.agg_diagnosis_procedure, rpt.agg_readmission_month, rpt.agg_revenue_month,
         rpt.bridge_encounter_diagnosis, rpt.bridge_encounter_procedure,
         rpt.fact_billing, rpt.quarantine_billing, rpt.fact_encounter, rpt.quarantine_encounter;

-- 4a. Duplicate encounters (F-09): same patient, provider, visit type and admission date. Keep the lowest ID.
INSERT INTO rpt.quarantine_encounter (encounter_id, reason, kept_encounter_id)
SELECT encounter_id, 'duplicate encounter (same patient, provider, visit type, admission date)', kept
FROM  (SELECT encounter_id,
              min(encounter_id) OVER (PARTITION BY patient_id, provider_id, visit_type, admission_date) AS kept
       FROM   staging.encounters) x
WHERE  encounter_id <> kept;

-- 4b. Resolve every reference once, into a working table.
CREATE TEMP TABLE enc ON COMMIT DROP AS
SELECT e.encounter_id, e.patient_id,
       coalesce(pt.patient_key, -1)                AS patient_key,
       coalesce(pt.person_key, e.patient_id, -1)   AS person_key,   -- unknown patients still link by ID
       e.provider_id,
       coalesce(pv.provider_key, -1)               AS provider_key,
       CASE WHEN dv.department_key IS NOT NULL                       THEN dv.department_key
            WHEN pv.department_key IS NOT NULL AND pv.department_key <> -1 THEN pv.department_key
            ELSE -1 END                            AS department_key,
       CASE WHEN dv.department_key IS NOT NULL                       THEN 'recorded on visit'
            WHEN pv.department_key IS NOT NULL AND pv.department_key <> -1 THEN 'estimated from provider history'
            ELSE 'unknown' END                     AS department_source,
       coalesce(rs.specialty_key, -1)              AS recorded_specialty_key,
       e.visit_type, e.admission_date, e.discharge_date, e.admission_source, e.discharge_disposition
FROM   staging.encounters e
LEFT   JOIN rpt.quarantine_encounter q ON q.encounter_id = e.encounter_id
LEFT   JOIN rpt.dim_patient   pt ON pt.patient_key = e.patient_id
LEFT   JOIN rpt.dim_provider  pv ON pv.provider_id = e.provider_id
                               AND e.admission_date >= pv.valid_from AND e.admission_date < pv.valid_to
LEFT   JOIN rpt.dim_department dv ON dv.department_key = e.department_id
LEFT   JOIN rpt.dim_specialty  rs ON rs.specialty_key  = e.specialty_id
WHERE  q.encounter_id IS NULL;

CREATE INDEX ON enc (patient_id, admission_date) INCLUDE (visit_type, encounter_id);
CREATE INDEX ON enc (person_key, admission_date) INCLUDE (visit_type, encounter_id);
ANALYZE enc;

-- 4c. The central fact, with readmission flags pre-computed for each definition.
INSERT INTO rpt.fact_encounter
SELECT x.encounter_id, x.patient_id, x.patient_key, x.person_key, x.provider_id, x.provider_key,
       x.department_key, x.department_source,
       CASE WHEN x.department_key <> -1 THEN d.specialty_key ELSE x.recorded_specialty_key END,
       x.recorded_specialty_key,
       x.visit_type, x.admission_date, date_trunc('month', x.admission_date)::date,
       x.discharge_date, x.discharge_date - x.admission_date,
       x.admission_source, x.discharge_disposition,
       array_remove(ARRAY[
           CASE WHEN x.discharge_date < x.admission_date                    THEN 'discharge_before_admission' END,
           CASE WHEN x.discharge_date IS NULL AND x.visit_type = 'inpatient' THEN 'open_inpatient' END,
           CASE WHEN x.patient_key = -1                                      THEN 'unknown_patient' END,
           CASE WHEN x.provider_key = -1                                     THEN 'unknown_provider' END,
           CASE WHEN x.department_source = 'estimated from provider history' THEN 'department_estimated' END
       ], NULL),
       -- literal: any discharge, any next encounter
       x.discharge_date IS NOT NULL,
       x.discharge_date IS NOT NULL AND EXISTS (
           SELECT 1 FROM enc n
           WHERE  n.patient_id = x.patient_id AND n.encounter_id <> x.encounter_id
             AND  n.admission_date BETWEEN x.discharge_date AND x.discharge_date + 30),
       -- inpatient: inpatient discharge with valid dates, next inpatient admission
       ip.is_index,
       ip.is_index AND EXISTS (
           SELECT 1 FROM enc n
           WHERE  n.patient_id = x.patient_id AND n.encounter_id <> x.encounter_id AND n.visit_type = 'inpatient'
             AND  n.admission_date BETWEEN x.discharge_date AND x.discharge_date + 30),
       -- eligible: as inpatient, minus deaths, transfers and planned readmissions
       el.is_index,
       el.is_index AND EXISTS (
           SELECT 1 FROM enc n
           WHERE  n.patient_id = x.patient_id AND n.encounter_id <> x.encounter_id AND n.visit_type = 'inpatient'
             AND  n.admission_date BETWEEN x.discharge_date AND x.discharge_date + 30),
       el.is_index AND EXISTS (
           SELECT 1 FROM enc n
           WHERE  n.person_key = x.person_key AND n.encounter_id <> x.encounter_id AND n.visit_type = 'inpatient'
             AND  n.admission_date BETWEEN x.discharge_date AND x.discharge_date + 30)
FROM   enc x
JOIN   rpt.dim_department d ON d.department_key = x.department_key
CROSS  JOIN LATERAL (SELECT x.visit_type = 'inpatient' AND x.discharge_date IS NOT NULL
                            AND x.discharge_date >= x.admission_date AS is_index) ip
CROSS  JOIN LATERAL (SELECT ip.is_index AND coalesce(x.discharge_disposition, '')
                            NOT IN ('expired', 'transferred', 'planned_readmission') AS is_index) el;

-- 4d. Bridges: one row per encounter per (normalised) diagnosis, and per procedure.
INSERT INTO rpt.bridge_encounter_diagnosis (encounter_id, diagnosis_key, is_primary, source_rows)
SELECT d.encounter_id, rpt.normalise_icd10(d.icd10_code), bool_or(coalesce(d.is_primary, false)), count(*)
FROM   staging.diagnoses d JOIN rpt.fact_encounter f ON f.encounter_id = d.encounter_id
WHERE  d.icd10_code IS NOT NULL
GROUP  BY 1, 2;

INSERT INTO rpt.bridge_encounter_procedure (encounter_id, procedure_key, source_rows)
SELECT p.encounter_id, btrim(p.cpt_code), count(*)
FROM   staging.procedures p JOIN rpt.fact_encounter f ON f.encounter_id = p.encounter_id
WHERE  p.cpt_code IS NOT NULL
GROUP  BY 1, 2;

-- 4e. Bills. Exact duplicates (F-07) to quarantine; bills of a duplicate encounter follow the kept one;
--     bills with no encounter stay, as Unattributed (F-10).
INSERT INTO rpt.quarantine_billing (billing_id, reason, kept_billing_id)
SELECT billing_id, 'exact duplicate bill', kept
FROM  (SELECT billing_id,
              min(billing_id) OVER (PARTITION BY encounter_id, charge_amount, billed_at, payer_type,
                                                 paid_amount, payment_status) AS kept
       FROM   staging.billing) x
WHERE  billing_id <> kept;

INSERT INTO rpt.fact_billing
SELECT b.billing_id, b.encounter_id, f.encounter_id, coalesce(f.specialty_key, -1),
       b.billed_at, date_trunc('month', b.billed_at)::date, b.payer_type, b.payment_status,
       b.charge_amount, b.paid_amount,
       array_remove(ARRAY[
           CASE WHEN f.encounter_id IS NULL             THEN 'no_matching_encounter' END,
           CASE WHEN b.charge_amount <= 0               THEN 'zero_or_negative_charge' END,
           CASE WHEN b.paid_amount > b.charge_amount    THEN 'paid_more_than_charged' END
       ], NULL)
FROM   staging.billing b
LEFT   JOIN rpt.quarantine_billing   qb ON qb.billing_id   = b.billing_id
LEFT   JOIN rpt.quarantine_encounter qe ON qe.encounter_id = b.encounter_id
LEFT   JOIN rpt.fact_encounter       f  ON f.encounter_id  = coalesce(qe.kept_encounter_id, b.encounter_id)
WHERE  qb.billing_id IS NULL;

-- 4f. Pre-computed summaries, one per question (ADR-005).
INSERT INTO rpt.agg_visits_month
SELECT specialty_key, admission_month, visit_type, count(*),
       count(DISTINCT patient_id), count(DISTINCT person_key),
       count(*) FILTER (WHERE department_source <> 'recorded on visit')
FROM   rpt.fact_encounter
GROUP  BY 1, 2, 3;

INSERT INTO rpt.agg_diagnosis_procedure
SELECT bd.diagnosis_key, bp.procedure_key, count(*)
FROM   rpt.bridge_encounter_diagnosis bd
JOIN   rpt.bridge_encounter_procedure bp ON bp.encounter_id = bd.encounter_id
GROUP  BY 1, 2;

INSERT INTO rpt.agg_readmission_month
SELECT f.specialty_key, date_trunc('month', f.discharge_date)::date, v.definition_key,
       count(*), count(*) FILTER (WHERE v.readmitted)
FROM   rpt.fact_encounter f
CROSS  JOIN LATERAL (VALUES
           ('literal',                f.is_index_literal,   f.readmitted_literal),
           ('inpatient',              f.is_index_inpatient, f.readmitted_inpatient),
           ('inpatient_excl',         f.is_index_eligible,  f.readmitted_eligible),
           ('inpatient_excl_matched', f.is_index_eligible,  f.readmitted_eligible_matched)
       ) AS v (definition_key, is_index, readmitted)
WHERE  v.is_index
GROUP  BY 1, 2, 3;

INSERT INTO rpt.agg_revenue_month
SELECT specialty_key, billed_month, count(*), coalesce(sum(charge_amount), 0), coalesce(sum(paid_amount), 0),
       coalesce(sum(charge_amount) FILTER (WHERE payment_status IS DISTINCT FROM 'written_off'), 0)
FROM   rpt.fact_billing
GROUP  BY 1, 2;

-- =============================================================== 5. keys, data-quality checks and the gate
SELECT ops.set_fact_foreign_keys(true);      -- fails the refresh if any fact row points at a missing dimension row

INSERT INTO ops.dq_result (checked_at, refresh_id, check_name, observed, max_allowed, severity, passed)
SELECT now(), nullif(current_setting('ops.refresh_id', true), '')::bigint,
       c.check_name, m.observed, c.max_allowed, c.severity, coalesce(m.observed <= c.max_allowed, false)
FROM (VALUES
  ('reconcile_encounters', (SELECT count(*) FROM staging.encounters)
                         - (SELECT count(*) FROM rpt.fact_encounter) - (SELECT count(*) FROM rpt.quarantine_encounter)),
  ('reconcile_bills',      (SELECT count(*) FROM staging.billing)
                         - (SELECT count(*) FROM rpt.fact_billing) - (SELECT count(*) FROM rpt.quarantine_billing)),
  ('reconcile_charged',    abs((SELECT coalesce(sum(charge_amount), 0) FROM staging.billing)
                         - (SELECT coalesce(sum(charge_amount), 0) FROM rpt.fact_billing)
                         - (SELECT coalesce(sum(b.charge_amount), 0) FROM rpt.quarantine_billing q
                                   JOIN staging.billing b USING (billing_id)))),
  ('reconcile_summary_visits',  (SELECT sum(encounters) FROM rpt.agg_visits_month) - (SELECT count(*) FROM rpt.fact_encounter)),
  ('reconcile_summary_revenue', abs((SELECT sum(charged) FROM rpt.agg_revenue_month)
                              - (SELECT coalesce(sum(charge_amount), 0) FROM rpt.fact_billing))),
  ('provider_history_overlaps', (SELECT count(*) FROM rpt.dim_provider a JOIN rpt.dim_provider b
                                  ON a.provider_id = b.provider_id AND a.provider_key < b.provider_key
                                 AND a.valid_from < b.valid_to AND b.valid_from < a.valid_to)),
  ('provider_current_rows_wrong', (SELECT count(*) FROM (SELECT provider_id FROM rpt.dim_provider
                                    WHERE provider_id IS NOT NULL GROUP BY provider_id
                                    HAVING count(*) FILTER (WHERE is_current) <> 1) x)),
  ('encounters_drop_pct',  (SELECT coalesce(greatest(0, 100.0 * ((l.row_counts->>'staging.encounters')::numeric
                                   - (SELECT count(*) FROM staging.encounters)) / nullif((l.row_counts->>'staging.encounters')::numeric, 0)), 0)
                            FROM (SELECT 1) one LEFT JOIN LATERAL (SELECT row_counts FROM ops.refresh_log
                                  WHERE status = 'success' ORDER BY refresh_id DESC LIMIT 1) l ON true)),
  ('visit_department_missing_pct', (SELECT 100.0 * count(*) FILTER (WHERE department_id IS NULL) / nullif(count(*), 0)
                                    FROM staging.encounters
                                    WHERE admission_date >= (SELECT min(admission_date) FROM staging.encounters
                                                             WHERE department_id IS NOT NULL))),
  ('orphan_bills_pct',     (SELECT 100.0 * count(*) FILTER (WHERE attributed_encounter_id IS NULL) / nullif(count(*), 0) FROM rpt.fact_billing)),
  ('duplicate_bills_pct',  100.0 * (SELECT count(*) FROM rpt.quarantine_billing) / nullif((SELECT count(*) FROM staging.billing), 0)),
  ('duplicate_encounters_pct', 100.0 * (SELECT count(*) FROM rpt.quarantine_encounter) / nullif((SELECT count(*) FROM staging.encounters), 0)),
  ('unknown_patient_pct',  (SELECT 100.0 * count(*) FILTER (WHERE patient_key = -1) / nullif(count(*), 0) FROM rpt.fact_encounter)),
  ('unknown_provider_pct', (SELECT 100.0 * count(*) FILTER (WHERE provider_key = -1) / nullif(count(*), 0) FROM rpt.fact_encounter)),
  ('discharge_before_admission_pct', (SELECT 100.0 * count(*) FILTER (WHERE 'discharge_before_admission' = ANY (dq_flags)) / nullif(count(*), 0) FROM rpt.fact_encounter)),
  ('open_inpatient_pct',   (SELECT 100.0 * count(*) FILTER (WHERE discharge_date IS NULL) / nullif(count(*), 0)
                            FROM rpt.fact_encounter WHERE visit_type = 'inpatient')),
  ('undotted_icd10_pct',   (SELECT 100.0 * count(*) FILTER (WHERE length(icd10_code) > 3 AND position('.' IN icd10_code) = 0) / nullif(count(*), 0)
                            FROM staging.diagnoses))
) AS m (check_name, observed)
JOIN ops.dq_check c USING (check_name);

SELECT ops.fail_if(count(*) > 0, string_agg(check_name || ' = ' || round(observed, 3) || ' (max ' || max_allowed || ')', '; '))
FROM   ops.dq_result
WHERE  checked_at = now() AND severity = 'block' AND NOT passed;

-- =============================================================== 6. statistics for the planner
ANALYZE rpt.fact_encounter, rpt.fact_billing, rpt.bridge_encounter_diagnosis, rpt.bridge_encounter_procedure,
        rpt.agg_visits_month, rpt.agg_diagnosis_procedure, rpt.agg_readmission_month, rpt.agg_revenue_month,
        rpt.dim_provider, rpt.dim_patient;
