-- Remaining profiling checks:
--   1. Coding lag: do the most recent encounters lack diagnoses/procedures (not coded yet)?
--   2. Revenue under three candidate definitions (what Q4 would report under each).
--   3. How many dates of birth are impossible?
--
-- Result (sample data, 2026-12-02):
--   1. no coding lag: Aug 2026 97.9% with diagnosis vs 98.0% baseline; procedures flat (~60-62%).
--   2. charged 265,274,207.01 | paid 183,612,932.65 (69.2%) | charged excl. written off 211,953,030.25 (79.9%)
--      duplicate copies removed: charged 264,401,386.41 | paid 183,016,148.43 | excl. w/o 211,225,568.64
--      -> definition moves Q4 by ~31%; duplicate bills by 0.33%.
--   3. DOB: 28 after window end, 70 older than 120, 1,645 born after registration (antenatal registration?).

SET search_path TO clinical;

-- 1. Share of encounters with diagnoses / procedures, by admission month.
--    A drop in the last weeks = coding lag (records not finished yet), which would deflate recent Q2 counts.
SELECT date_trunc('month', e.admission_date)::date                                          AS month,
       count(*)                                                                            AS encounters,
       round(100.0 * count(*) FILTER (WHERE EXISTS (SELECT 1 FROM diagnoses  d WHERE d.encounter_id = e.encounter_id)) / count(*), 1) AS pct_with_diagnosis,
       round(100.0 * count(*) FILTER (WHERE EXISTS (SELECT 1 FROM procedures p WHERE p.encounter_id = e.encounter_id)) / count(*), 1) AS pct_with_procedure
FROM   encounters e
WHERE  e.admission_date >= DATE '2026-03-01'          -- earlier months shown as a baseline below
GROUP  BY 1
UNION ALL
SELECT NULL,                                          -- baseline: everything before March 2026
       count(*),
       round(100.0 * count(*) FILTER (WHERE EXISTS (SELECT 1 FROM diagnoses  d WHERE d.encounter_id = e.encounter_id)) / count(*), 1),
       round(100.0 * count(*) FILTER (WHERE EXISTS (SELECT 1 FROM procedures p WHERE p.encounter_id = e.encounter_id)) / count(*), 1)
FROM   encounters e
WHERE  e.admission_date < DATE '2026-03-01'
ORDER  BY 1 NULLS FIRST;

-- 2. Total "revenue" under three definitions, raw vs with duplicate bill copies removed.
WITH dedup AS (
    SELECT b.*,
           row_number() OVER (PARTITION BY encounter_id, charge_amount, billed_at, payer_type ORDER BY billing_id) AS copy_no
    FROM   billing b
)
SELECT 'all bills (raw)'                                              AS scope,
       sum(charge_amount)                                             AS charged,
       sum(paid_amount)                                               AS paid,
       sum(charge_amount) FILTER (WHERE payment_status <> 'written_off') AS charged_excl_written_off
FROM   dedup
UNION ALL
SELECT 'duplicate copies removed',
       sum(charge_amount)                                             FILTER (WHERE copy_no = 1),
       sum(paid_amount)                                               FILTER (WHERE copy_no = 1),
       sum(charge_amount) FILTER (WHERE copy_no = 1 AND payment_status <> 'written_off')
FROM   dedup;

-- 3. Impossible dates of birth (relative to the end of the extract window, 2026-08-31).
SELECT count(*)                                                                          AS patients,
       count(*) FILTER (WHERE date_of_birth > DATE '2026-08-31')                         AS born_after_window_end,
       count(*) FILTER (WHERE date_of_birth > registered_at)                             AS born_after_registration,
       count(*) FILTER (WHERE date_of_birth < DATE '2026-08-31' - INTERVAL '120 years')  AS older_than_120,
       min(date_of_birth)                                                                AS earliest_dob,
       max(date_of_birth)                                                                AS latest_dob
FROM   patients;
