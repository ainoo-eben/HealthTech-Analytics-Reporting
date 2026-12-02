-- Time logic: do the dates make sense, within and across encounters?
-- Readmission (Q3) depends entirely on dates and on the order of a patient's visits,
-- so date problems translate directly into a wrong readmission rate.
-- Window of the extract: 2024-09-01 .. 2026-08-31.
--
-- Result (sample data, 2026-12-02):
--   discharge before admission: 180 (emergency 37, inpatient 41, outpatient 102), down to -4 days
--   open (no discharge): emergency 115, all admitted 2026-08-09..08-31 (legitimately still open);
--                        inpatient 450, admitted 2024-09-01..2026-08-31 (many never closed)
--   emergency: 23,128 of 28,542 multi-day, avg LOS 2.89 days (inpatient 2.86) -> visit type suspicious
--   diagnoses after discharge 314 (plausible: late coding); procedures after discharge 159,
--     of which 112 after the window end (future-dated)
--   timelines: 1,970 visits AFTER an 'expired' discharge (73% of 2,690) -> disposition unreliable
--              1,439 overlapping encounters
--              next visit within 30 days: 33,463 (literal rule, ~24%); inpatient->inpatient 2,101 (~7%);
--              of the literal ones, 1,645 marked planned_readmission

SET search_path TO clinical;

-- 1. Length of stay by visit type: discharge before admission? multi-day outpatient visits? open encounters?
SELECT visit_type,
       count(*)                                                           AS encounters,
       count(*) FILTER (WHERE discharge_date IS NULL)                     AS open_no_discharge,
       count(*) FILTER (WHERE discharge_date < admission_date)            AS discharge_before_admission,
       count(*) FILTER (WHERE discharge_date = admission_date)            AS same_day,
       count(*) FILTER (WHERE discharge_date > admission_date)            AS multi_day,
       min(discharge_date - admission_date)                               AS min_los_days,
       max(discharge_date - admission_date)                               AS max_los_days,
       round(avg(discharge_date - admission_date), 2)                     AS avg_los_days,
       min(admission_date) FILTER (WHERE discharge_date IS NULL)          AS open_first_admit,
       max(admission_date) FILTER (WHERE discharge_date IS NULL)          AS open_last_admit
FROM   encounters
GROUP  BY visit_type
ORDER  BY visit_type;

-- 2. Diagnoses and procedures dated outside their encounter's admission..discharge dates.
--    (Open encounters: only "before admission" can be judged.)
SELECT 'diagnoses'  AS child,
       count(*)                                                                          AS rows_checked,
       count(*) FILTER (WHERE d.diagnosed_at < e.admission_date)                         AS before_admission,
       count(*) FILTER (WHERE d.diagnosed_at > e.discharge_date)                         AS after_discharge,
       count(*) FILTER (WHERE d.diagnosed_at > DATE '2026-08-31')                        AS after_window_end
FROM   diagnoses d JOIN encounters e USING (encounter_id)
UNION ALL
SELECT 'procedures',
       count(*),
       count(*) FILTER (WHERE p.performed_at < e.admission_date),
       count(*) FILTER (WHERE p.performed_at > e.discharge_date),
       count(*) FILTER (WHERE p.performed_at > DATE '2026-08-31')
FROM   procedures p JOIN encounters e USING (encounter_id);

-- 3. Patient timelines: what happens after each encounter for the same patient?
--    expired_then_new_visit : a visit AFTER a discharge marked 'expired' (death) -> impossible
--    overlapping            : next admission starts before this encounter's discharge
--    next_within_30d        : next admission 0-30 days after discharge (the brief's literal readmission rule)
WITH ordered AS (
    SELECT patient_id,
           encounter_id,
           visit_type,
           admission_date,
           discharge_date,
           discharge_disposition,
           LEAD(admission_date) OVER (PARTITION BY patient_id ORDER BY admission_date, encounter_id) AS next_admission,
           LEAD(visit_type)     OVER (PARTITION BY patient_id ORDER BY admission_date, encounter_id) AS next_visit_type
    FROM   encounters
)
SELECT count(*)                                                                                   AS encounters,
       count(*) FILTER (WHERE discharge_disposition = 'expired' AND next_admission IS NOT NULL)   AS expired_then_new_visit,
       count(*) FILTER (WHERE next_admission < discharge_date)                                    AS overlapping,
       count(*) FILTER (WHERE next_admission - discharge_date BETWEEN 0 AND 30)                   AS next_within_30d,
       count(*) FILTER (WHERE next_admission - discharge_date BETWEEN 0 AND 30
                          AND visit_type = 'inpatient' AND next_visit_type = 'inpatient')          AS inpatient_to_inpatient_30d,
       count(*) FILTER (WHERE next_admission - discharge_date BETWEEN 0 AND 30
                          AND discharge_disposition = 'planned_readmission')                      AS within_30d_planned
FROM   ordered;
