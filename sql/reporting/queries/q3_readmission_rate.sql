-- Q3 (reporting layer): Which specialties keep readmitting patients?
-- Reads the pre-computed summary rpt.agg_readmission_month (counts per specialty, discharge month, definition).
-- Rates are computed from SUMMED counts (never by averaging monthly rates).
--
-- Four definitions side by side (descriptions in rpt.dim_readmission_definition):
--   literal                 the brief's wording: any discharge, any new encounter, same patient ID, 0-30 days
--   inpatient               inpatient discharge (valid dates) -> inpatient admission, 0-30 days
--   inpatient_excl          as inpatient, without stays ending in death, transfer or a planned readmission
--   inpatient_excl_matched  as inpatient_excl, linking duplicate registrations of the same person (F-04);
--                           the recommended definition (docs/client_memo.md)
-- Specialty = specialty at the time of the index (discharging) encounter. Duplicate encounters removed (F-09).

SET search_path TO rpt;

SELECT s.specialty_name,
       sum(a.index_discharges) FILTER (WHERE a.definition_key = 'inpatient_excl_matched') AS eligible_discharges,
       round(100.0 * sum(a.readmitted) FILTER (WHERE a.definition_key = 'literal')
                   / sum(a.index_discharges) FILTER (WHERE a.definition_key = 'literal'), 2)                AS rate_literal_pct,
       round(100.0 * sum(a.readmitted) FILTER (WHERE a.definition_key = 'inpatient')
                   / sum(a.index_discharges) FILTER (WHERE a.definition_key = 'inpatient'), 2)              AS rate_inpatient_pct,
       round(100.0 * sum(a.readmitted) FILTER (WHERE a.definition_key = 'inpatient_excl')
                   / sum(a.index_discharges) FILTER (WHERE a.definition_key = 'inpatient_excl'), 2)         AS rate_inpatient_excl_pct,
       round(100.0 * sum(a.readmitted) FILTER (WHERE a.definition_key = 'inpatient_excl_matched')
                   / sum(a.index_discharges) FILTER (WHERE a.definition_key = 'inpatient_excl_matched'), 2) AS rate_inpatient_excl_matched_pct
FROM   agg_readmission_month a
JOIN   dim_specialty         s USING (specialty_key)
GROUP  BY s.specialty_name
ORDER  BY rate_inpatient_excl_matched_pct DESC NULLS LAST, s.specialty_name;
