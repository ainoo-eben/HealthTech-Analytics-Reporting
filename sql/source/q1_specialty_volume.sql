-- Q1 (baseline, clinical schema as-is): How busy is each specialty, month by month?
-- Encounter volumes and distinct patients by specialty, month and visit type.
--
-- Definition used:
--   specialty = encounters.specialty_id (the specialty stored on the visit)
--   month     = month of admission_date
--   volume    = number of encounters; patients = number of distinct patient_id
-- As-is: no cleaning. Known issues that affect this answer and are NOT handled here:
--   F-05 visit specialty reflects the provider's CURRENT specialty, not the one at the time
--   F-09 duplicate encounters are counted;  F-04 duplicate patient registrations inflate distinct patients
--   F-12 "emergency" visit type questionable;  F-13 visits with a missing patient record are kept (counted)

SET search_path TO clinical;

SELECT s.specialty_name,
       date_trunc('month', e.admission_date)::date AS month,
       e.visit_type,
       count(*)                                    AS encounters,
       count(DISTINCT e.patient_id)                AS distinct_patients
FROM   encounters e
LEFT   JOIN specialties s USING (specialty_id)
GROUP  BY s.specialty_name, date_trunc('month', e.admission_date), e.visit_type
ORDER  BY s.specialty_name, month, e.visit_type;
