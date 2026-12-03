-- Q1 (reporting layer): How busy is each specialty, month by month?
-- Reads the pre-computed summary rpt.agg_visits_month (864 rows) instead of 554k+ encounters.
--
-- Differences from the source answer (sql/source/q1_specialty_volume.sql), all deliberate:
--   specialty = specialty AT THE TIME of the visit (department recorded on the visit from 1 July 2025;
--               estimated from provider history before that), not the provider's current one (F-05, F-06)
--   duplicate encounters are not counted (F-09)
--   distinct_persons also shown: duplicate registrations matched (F-04)
--   estimated_department = visits whose specialty rests on estimated history, so the reader sees the confidence

SET search_path TO rpt;

SELECT s.specialty_name,
       a.month,
       a.visit_type,
       a.encounters,
       a.distinct_patients,
       a.distinct_persons,
       a.encounters_estimated_department AS estimated_department
FROM   agg_visits_month a
JOIN   dim_specialty    s USING (specialty_key)
ORDER  BY s.specialty_name, a.month, a.visit_type;
