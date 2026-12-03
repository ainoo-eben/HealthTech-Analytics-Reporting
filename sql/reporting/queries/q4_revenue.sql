-- Q4 (reporting layer): Where does the money come from?
-- Reads the pre-computed summary rpt.agg_revenue_month (312 rows) instead of joining 546k+ bills to encounters.
--
-- Differences from the source answer, all deliberate:
--   exact duplicate bills removed (F-07)
--   specialty = specialty at the time of the visit (F-05, F-06)
--   charged excluding written-off bills shown as a third measure (F-11: the revenue definition is still open)
-- Same as source: month of billed_at; bills with no matching encounter kept as 'Unattributed' (F-10).

SET search_path TO rpt;

SELECT CASE WHEN a.specialty_key = -1 THEN 'Unattributed (no matching encounter)'
            ELSE s.specialty_name END AS specialty,
       a.month,
       a.bills,
       a.charged,
       a.paid,
       a.charged_excl_written_off
FROM   agg_revenue_month a
JOIN   dim_specialty     s USING (specialty_key)
ORDER  BY 1, 2;
