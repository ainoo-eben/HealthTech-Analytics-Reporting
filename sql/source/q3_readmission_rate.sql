-- Q3 (baseline, clinical schema as-is): Which specialties keep readmitting patients?
-- Readmission rate by specialty.
--
-- Definition used (the brief's literal wording):
--   index discharge = any encounter with a discharge_date (all visit types)
--   readmitted      = the same patient has ANOTHER encounter admitted 0-30 days after that discharge
--                     (on the discharge day itself counts, day 30 counts)
--   rate            = readmitted index discharges / all index discharges
--   specialty       = specialty stored on the DISCHARGING (index) encounter
-- Written as a separate EXISTS step so Postgres can use a hash semi-join on patient_id.
-- (EXISTS inside count(*) FILTER(...) would run once per discharge with a full scan each time.)
-- As-is: no cleaning. Known issues that affect this answer and are NOT handled here:
--   holes in the definition: outpatient follow-ups count, planned readmissions count, deaths count,
--        transfers count (see F-02 for why disposition cannot simply be used to fix this)
--   F-03 open encounters never start a window; negative stays; overlaps
--   F-04 duplicate patients hide readmissions;  F-09 duplicate encounters create 0-day readmissions
--   F-05 specialty is the provider's current one

SET search_path TO clinical;

WITH index_discharges AS (
    SELECT encounter_id, patient_id, specialty_id, discharge_date
    FROM   encounters
    WHERE  discharge_date IS NOT NULL
),
readmitted AS (
    SELECT i.encounter_id
    FROM   index_discharges i
    WHERE  EXISTS (
               SELECT 1
               FROM   encounters n
               WHERE  n.patient_id     = i.patient_id
                 AND  n.encounter_id  <> i.encounter_id
                 AND  n.admission_date BETWEEN i.discharge_date AND i.discharge_date + 30
           )
)
SELECT s.specialty_name,
       count(*)                                              AS index_discharges,
       count(r.encounter_id)                                 AS readmitted,
       round(100.0 * count(r.encounter_id) / count(*), 2)    AS readmission_rate_pct
FROM   index_discharges i
LEFT   JOIN readmitted  r USING (encounter_id)
LEFT   JOIN specialties s USING (specialty_id)
GROUP  BY s.specialty_name
ORDER  BY readmission_rate_pct DESC;
