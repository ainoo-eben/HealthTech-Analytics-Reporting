-- Reporting layer: schema (DDL). Run in the REPORTING database.
--
-- Safe to re-run: persistent objects use IF NOT EXISTS, so re-running never deletes
-- provider history (dim_provider) or the refresh log. Only the foreign-table
-- definitions (schema src) are dropped and re-imported, because they hold no data.
--
-- Run:  docker compose exec db psql -U healthtech -d reporting -f /workspace/sql/reporting/01_schema.sql
-- Optional: -v source_db=<name> to read from another clinical database (used by the tests).
--
-- Schemas:
--   src      foreign tables: the clinical tables, read through postgres_fdw (no data stored)
--   staging  one exact copy of the source per refresh (one consistent snapshot)
--   rpt      the star schema: dimensions, facts, bridges and pre-computed summaries
--   ops      refresh log and data-quality checks

\set ON_ERROR_STOP on
\if :{?source_db}
\else
  \set source_db healthtech
\endif

-- ---------------------------------------------------------------- connection to the source
CREATE EXTENSION IF NOT EXISTS postgres_fdw;
CREATE SERVER IF NOT EXISTS clinical_src FOREIGN DATA WRAPPER postgres_fdw
       OPTIONS (dbname :'source_db');
CREATE USER MAPPING IF NOT EXISTS FOR CURRENT_USER SERVER clinical_src
       OPTIONS (user 'clinical_reader');

DROP SCHEMA IF EXISTS src CASCADE;
CREATE SCHEMA src;
IMPORT FOREIGN SCHEMA clinical FROM SERVER clinical_src INTO src;

CREATE SCHEMA IF NOT EXISTS staging;
CREATE SCHEMA IF NOT EXISTS rpt;
CREATE SCHEMA IF NOT EXISTS ops;

-- ---------------------------------------------------------------- staging: same columns as the source
CREATE TABLE IF NOT EXISTS staging.specialties (LIKE src.specialties);
CREATE TABLE IF NOT EXISTS staging.departments (LIKE src.departments);
CREATE TABLE IF NOT EXISTS staging.providers   (LIKE src.providers);
CREATE TABLE IF NOT EXISTS staging.patients    (LIKE src.patients);
CREATE TABLE IF NOT EXISTS staging.encounters  (LIKE src.encounters);
CREATE TABLE IF NOT EXISTS staging.diagnoses   (LIKE src.diagnoses);
CREATE TABLE IF NOT EXISTS staging.procedures  (LIKE src.procedures);
CREATE TABLE IF NOT EXISTS staging.billing     (LIKE src.billing);

-- ---------------------------------------------------------------- helper
-- ICD-10 codes arrive with and without the dot (F-08). Standard form: dot after the 3rd character.
CREATE OR REPLACE FUNCTION rpt.normalise_icd10(code text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$     -- a single expression, so Postgres inlines it
    SELECT CASE WHEN length(replace(btrim(code), '.', '')) > 3
                THEN upper(substr(replace(btrim(code), '.', ''), 1, 3) || '.' || substr(replace(btrim(code), '.', ''), 4))
                ELSE upper(replace(btrim(code), '.', '')) END
$$;

-- ---------------------------------------------------------------- dimensions (upserted, keys stable)
CREATE TABLE IF NOT EXISTS rpt.dim_date (
    date_key     date PRIMARY KEY,
    month_start  date NOT NULL,
    year         int  NOT NULL,
    quarter      int  NOT NULL,
    month        int  NOT NULL,
    month_name   text NOT NULL
);

CREATE TABLE IF NOT EXISTS rpt.dim_specialty (
    specialty_key   int  PRIMARY KEY,          -- = source specialty_id; -1 = Unknown
    specialty_name  text NOT NULL
);

CREATE TABLE IF NOT EXISTS rpt.dim_department (
    department_key   int  PRIMARY KEY,         -- = source department_id; -1 = Unknown
    department_name  text NOT NULL,
    hospital_id      int,
    hospital_name    text,
    specialty_key    int  NOT NULL REFERENCES rpt.dim_specialty  -- department type = specialty (by name)
);

-- Provider with department history: Slowly Changing Dimension type 2 (ADR-006).
-- One row per provider per period. Intervals are half-open: valid_from <= date < valid_to.
CREATE TABLE IF NOT EXISTS rpt.dim_provider (
    provider_key    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,  -- -1 = Unknown provider
    provider_id     int,
    full_name       text,
    npi             text,
    active          boolean,
    hired_at        date,
    department_key  int  NOT NULL REFERENCES rpt.dim_department,
    specialty_key   int  NOT NULL REFERENCES rpt.dim_specialty,
    valid_from      date NOT NULL,
    valid_to        date NOT NULL,
    is_current      boolean NOT NULL,
    change_source   text NOT NULL,   -- how this row was learned
    confidence      text NOT NULL,   -- how far its use for visits before 1 July 2025 can be trusted
    CHECK (valid_from <= valid_to)
);
CREATE UNIQUE INDEX IF NOT EXISTS dim_provider_one_current
    ON rpt.dim_provider (provider_id) WHERE is_current;
CREATE INDEX IF NOT EXISTS dim_provider_lookup
    ON rpt.dim_provider (provider_id, valid_from, valid_to);

-- Patients: no names, no exact birth date, no city (data minimisation).
CREATE TABLE IF NOT EXISTS rpt.dim_patient (
    patient_key    int  PRIMARY KEY,           -- = source patient_id; -1 = Unknown
    person_key     int  NOT NULL,              -- matched identity (F-04): lowest ID among duplicates
    sex            text NOT NULL,              -- female | male | unknown (F-15)
    birth_year     int,                        -- NULL when the birth date is impossible (F-16)
    region         text,
    registered_at  date
);

CREATE TABLE IF NOT EXISTS rpt.dim_diagnosis (
    diagnosis_key      text PRIMARY KEY,       -- normalised ICD-10 code, e.g. R07.9
    icd10_description  text
);

CREATE TABLE IF NOT EXISTS rpt.dim_procedure (
    procedure_key    text PRIMARY KEY,         -- CPT code
    cpt_description  text
);

CREATE TABLE IF NOT EXISTS rpt.dim_readmission_definition (
    definition_key  text PRIMARY KEY,
    sort_order      int  NOT NULL,
    description     text NOT NULL
);

-- ---------------------------------------------------------------- facts (rebuilt every refresh)
-- Central fact: ONE ROW PER REAL ENCOUNTER (duplicates moved to quarantine). ADR-003.
CREATE TABLE IF NOT EXISTS rpt.fact_encounter (
    encounter_id            int  PRIMARY KEY,
    patient_id              int,                -- as recorded (may not exist in patients, F-13)
    patient_key             int  NOT NULL,
    person_key              int  NOT NULL,      -- matched identity, used for readmission linking
    provider_id             int,
    provider_key            bigint NOT NULL,   -- version valid on admission date
    department_key          int  NOT NULL,   -- department AT THE TIME
    department_source       text NOT NULL CHECK (department_source IN
                              ('recorded on visit', 'estimated from provider history', 'unknown')),
    specialty_key           int  NOT NULL,    -- specialty AT THE TIME
    recorded_specialty_key  int  NOT NULL,    -- as stored by the front end (F-05)
    visit_type              text NOT NULL,
    admission_date          date NOT NULL,
    admission_month         date NOT NULL,
    discharge_date          date,
    length_of_stay_days     int,
    admission_source        text,
    discharge_disposition   text,
    dq_flags                text[] NOT NULL DEFAULT '{}',
    -- readmission, pre-computed per definition (see dim_readmission_definition)
    is_index_literal        boolean NOT NULL,
    readmitted_literal      boolean NOT NULL,
    is_index_inpatient      boolean NOT NULL,
    readmitted_inpatient    boolean NOT NULL,
    is_index_eligible       boolean NOT NULL,
    readmitted_eligible     boolean NOT NULL,
    readmitted_eligible_matched boolean NOT NULL
);

CREATE TABLE IF NOT EXISTS rpt.quarantine_encounter (
    encounter_id       int  PRIMARY KEY,
    reason             text NOT NULL,
    kept_encounter_id  int  NOT NULL
);

-- Many-to-many: diagnoses and procedures each hang off the encounter (ADR-004).
CREATE TABLE IF NOT EXISTS rpt.bridge_encounter_diagnosis (
    encounter_id   int  NOT NULL,
    diagnosis_key  text NOT NULL,
    is_primary     boolean NOT NULL,
    source_rows    int  NOT NULL,              -- >1 where the same diagnosis was recorded twice (F-08)
    PRIMARY KEY (encounter_id, diagnosis_key)
);

CREATE TABLE IF NOT EXISTS rpt.bridge_encounter_procedure (
    encounter_id   int  NOT NULL,
    procedure_key  text NOT NULL,
    source_rows    int  NOT NULL,              -- how many times the procedure was performed
    PRIMARY KEY (encounter_id, procedure_key)
);

-- Bills have their own grain: one row per bill (duplicates moved to quarantine).
CREATE TABLE IF NOT EXISTS rpt.fact_billing (
    billing_id               int  PRIMARY KEY,
    encounter_id             int,               -- as recorded
    attributed_encounter_id  int,  -- NULL = no matching encounter (F-10)
    specialty_key            int  NOT NULL, -- -1 = Unattributed
    billed_date              date NOT NULL,
    billed_month             date NOT NULL,
    payer_type               text,
    payment_status           text,
    charge_amount            numeric(12,2),
    paid_amount              numeric(12,2),
    dq_flags                 text[] NOT NULL DEFAULT '{}'
);

CREATE TABLE IF NOT EXISTS rpt.quarantine_billing (
    billing_id       int  PRIMARY KEY,
    reason           text NOT NULL,
    kept_billing_id  int  NOT NULL
);

-- ---------------------------------------------------------------- pre-computed summaries (ADR-005)
-- Q1. Distinct patients are NOT additive across months or visit types: query this table at its own grain.
CREATE TABLE IF NOT EXISTS rpt.agg_visits_month (
    specialty_key        int  NOT NULL REFERENCES rpt.dim_specialty,
    month                date NOT NULL,
    visit_type           text NOT NULL,
    encounters           int  NOT NULL,
    distinct_patients    int  NOT NULL,        -- patient IDs as recorded
    distinct_persons     int  NOT NULL,        -- after matching duplicate registrations
    encounters_estimated_department int NOT NULL,  -- visits whose specialty comes from estimated history
    PRIMARY KEY (specialty_key, month, visit_type)
);

-- Q2.
CREATE TABLE IF NOT EXISTS rpt.agg_diagnosis_procedure (
    diagnosis_key  text NOT NULL REFERENCES rpt.dim_diagnosis,
    procedure_key  text NOT NULL REFERENCES rpt.dim_procedure,
    encounters     int  NOT NULL,
    PRIMARY KEY (diagnosis_key, procedure_key)
);

-- Q3. Counts (not rates) so they can be summed over months; rate = sum(readmitted) / sum(index).
CREATE TABLE IF NOT EXISTS rpt.agg_readmission_month (
    specialty_key     int  NOT NULL REFERENCES rpt.dim_specialty,
    discharge_month   date NOT NULL,
    definition_key    text NOT NULL REFERENCES rpt.dim_readmission_definition,
    index_discharges  int  NOT NULL,
    readmitted        int  NOT NULL,
    PRIMARY KEY (specialty_key, discharge_month, definition_key)
);

-- Q4.
CREATE TABLE IF NOT EXISTS rpt.agg_revenue_month (
    specialty_key             int  NOT NULL REFERENCES rpt.dim_specialty,
    month                     date NOT NULL,
    bills                     int  NOT NULL,
    charged                   numeric(14,2) NOT NULL,
    paid                      numeric(14,2) NOT NULL,
    charged_excl_written_off  numeric(14,2) NOT NULL,
    PRIMARY KEY (specialty_key, month)
);

-- ---------------------------------------------------------------- operations
CREATE TABLE IF NOT EXISTS ops.refresh_log (
    refresh_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    started_at    timestamptz NOT NULL DEFAULT now(),
    finished_at   timestamptz,
    status        text NOT NULL CHECK (status IN ('running', 'success', 'failed', 'abandoned')),
    row_counts    jsonb,
    message       text
);

-- Data-quality checks run inside every refresh (the improvement beyond the brief).
-- severity 'block': the refresh is rolled back and yesterday's data stays in place.
-- severity 'warn' : the refresh completes and the breach is recorded in ops.dq_result.
CREATE TABLE IF NOT EXISTS ops.dq_check (
    check_name   text PRIMARY KEY,
    finding      text NOT NULL,       -- link to docs/data_findings.md
    description  text NOT NULL,
    max_allowed  numeric NOT NULL,
    severity     text NOT NULL CHECK (severity IN ('block', 'warn'))
);

CREATE TABLE IF NOT EXISTS ops.dq_result (
    checked_at   timestamptz NOT NULL,
    refresh_id   bigint,
    check_name   text NOT NULL REFERENCES ops.dq_check,
    observed     numeric,
    max_allowed  numeric NOT NULL,
    severity     text NOT NULL,
    passed       boolean NOT NULL,
    PRIMARY KEY (checked_at, check_name)
);

CREATE OR REPLACE FUNCTION ops.fail_if(condition boolean, message text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    IF condition THEN
        RAISE EXCEPTION 'Refresh stopped by data-quality gate: %', message;
    END IF;
END $$;

CREATE OR REPLACE VIEW ops.dq_latest AS
SELECT r.check_name, c.finding, c.description, r.observed, r.max_allowed, r.severity, r.passed, r.checked_at
FROM   ops.dq_result r JOIN ops.dq_check c USING (check_name)
WHERE  r.checked_at = (SELECT max(checked_at) FROM ops.dq_result)
ORDER  BY r.passed, r.severity, r.check_name;

-- ---------------------------------------------------------------- reference rows
INSERT INTO rpt.dim_readmission_definition VALUES
  ('literal',            1, 'Brief''s wording: any discharge, then any new encounter for the same patient ID within 0-30 days'),
  ('inpatient',          2, 'Inpatient discharge (valid dates), then an inpatient admission for the same patient ID within 0-30 days'),
  ('inpatient_excl',     3, 'As inpatient, excluding index stays that ended in death, transfer or a planned readmission'),
  ('inpatient_excl_matched', 4, 'As inpatient_excl, linking visits by matched person instead of patient ID (duplicate registrations, F-04)')
ON CONFLICT (definition_key) DO UPDATE SET sort_order = EXCLUDED.sort_order, description = EXCLUDED.description;

-- Thresholds: rates in percent. Baselines measured on the extract (sample and scaled) are in the description.
INSERT INTO ops.dq_check VALUES
  ('reconcile_encounters',          'F-09', 'Source encounters minus (fact + quarantine). Must be 0.', 0, 'block'),
  ('reconcile_bills',               'F-07', 'Source bills minus (fact + quarantine). Must be 0.', 0, 'block'),
  ('reconcile_charged',             'F-07', 'Source charged minus (fact + quarantined charged). Must be 0.', 0, 'block'),
  ('reconcile_summary_visits',      '-',    'Q1 summary visits minus fact visits. Must be 0.', 0, 'block'),
  ('reconcile_summary_revenue',     '-',    'Q4 summary charged minus fact charged. Must be 0.', 0, 'block'),
  ('provider_history_overlaps',     'F-06', 'Provider history periods that overlap. Must be 0.', 0, 'block'),
  ('provider_current_rows_wrong',   'F-06', 'Providers without exactly one current history row. Must be 0.', 0, 'block'),
  ('encounters_drop_pct',           '-',    'Fall in source encounters since the last successful refresh (catches a partial extract).', 5, 'block'),
  ('visit_department_missing_pct',  'F-06', 'Visits since the upgrade with no department recorded. Baseline 0%.', 0.5, 'block'),
  ('orphan_bills_pct',              'F-10', 'Bills with no matching encounter. Baseline 0.23%.', 1, 'warn'),
  ('duplicate_bills_pct',           'F-07', 'Exact duplicate bills. Baseline 0.31%.', 1, 'warn'),
  ('duplicate_encounters_pct',      'F-09', 'Duplicate encounters. Baseline 0.19%.', 1, 'warn'),
  ('unknown_patient_pct',           'F-13', 'Encounters whose patient does not exist. Baseline 0.07%.', 0.5, 'warn'),
  ('unknown_provider_pct',          'F-13', 'Encounters whose provider does not exist. Baseline 0.17%.', 0.5, 'warn'),
  ('discharge_before_admission_pct','F-03', 'Encounters discharged before admission. Baseline 0.13%.', 0.5, 'warn'),
  ('open_inpatient_pct',            'F-03', 'Inpatient stays with no discharge date. Baseline 1.5%.', 3, 'warn'),
  ('undotted_icd10_pct',            'F-08', 'Diagnosis rows whose code lacks the dot. Baseline 5.9%.', 12, 'warn')
ON CONFLICT (check_name) DO UPDATE
   SET finding = EXCLUDED.finding, description = EXCLUDED.description,
       max_allowed = EXCLUDED.max_allowed, severity = EXCLUDED.severity;

-- ---------------------------------------------------------------- foreign keys of the bulk-loaded tables
-- Declared here once. The refresh drops them before its bulk inserts and re-adds them before commit
-- (the bulk-load pattern from the Postgres manual): every key is still validated on every refresh,
-- in one pass per key instead of one lookup per row.
CREATE OR REPLACE FUNCTION ops.set_fact_foreign_keys(enabled boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE fk record;
BEGIN
    FOR fk IN SELECT * FROM (VALUES
        ('rpt.fact_encounter',             'fk_fact_encounter_patient',     '(patient_key) REFERENCES rpt.dim_patient'),
        ('rpt.fact_encounter',             'fk_fact_encounter_provider',    '(provider_key) REFERENCES rpt.dim_provider'),
        ('rpt.fact_encounter',             'fk_fact_encounter_department',  '(department_key) REFERENCES rpt.dim_department'),
        ('rpt.fact_encounter',             'fk_fact_encounter_specialty',   '(specialty_key) REFERENCES rpt.dim_specialty'),
        ('rpt.fact_encounter',             'fk_fact_encounter_recorded_specialty', '(recorded_specialty_key) REFERENCES rpt.dim_specialty'),
        ('rpt.fact_encounter',             'fk_fact_encounter_admission_date', '(admission_date) REFERENCES rpt.dim_date'),
        ('rpt.bridge_encounter_diagnosis', 'fk_bridge_diagnosis_encounter', '(encounter_id) REFERENCES rpt.fact_encounter'),
        ('rpt.bridge_encounter_diagnosis', 'fk_bridge_diagnosis_diagnosis', '(diagnosis_key) REFERENCES rpt.dim_diagnosis'),
        ('rpt.bridge_encounter_procedure', 'fk_bridge_procedure_encounter', '(encounter_id) REFERENCES rpt.fact_encounter'),
        ('rpt.bridge_encounter_procedure', 'fk_bridge_procedure_procedure', '(procedure_key) REFERENCES rpt.dim_procedure'),
        ('rpt.fact_billing',               'fk_fact_billing_encounter',     '(attributed_encounter_id) REFERENCES rpt.fact_encounter'),
        ('rpt.fact_billing',               'fk_fact_billing_specialty',     '(specialty_key) REFERENCES rpt.dim_specialty')
    ) AS v (tbl, name, definition)
    LOOP
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT IF EXISTS %I', fk.tbl, fk.name);
        IF enabled THEN
            EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I FOREIGN KEY %s', fk.tbl, fk.name, fk.definition);
        END IF;
    END LOOP;
END $$;

SELECT ops.set_fact_foreign_keys(true);
