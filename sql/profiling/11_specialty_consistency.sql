-- Specialty consistency: Q1, Q3 and Q4 group by specialty, which the data records in three places:
--   encounters.specialty_id  - "denormalised copy written by the front end" on each visit
--   providers.specialty_id   - the provider's specialty TODAY (no history)
--   department name          - departments are named after specialties; known per visit from 2025-07-01
-- When they disagree, which one should define "specialty" in the reports?
--
-- Result (sample data, 2026-12-02):
--   1. encounter vs provider's current specialty differs 1.1% before / 1.0% after the upgrade (617 / 780).
--   2. after the upgrade, encounter specialty vs department-at-the-time name differs 3.3% (2,681 of 81,254).
--   3. provider specialty = current department name for all 318 -> provider specialty is overwritten on a
--      move, so specialty history is lost exactly like department history.
--   4. disagreement 1.0% for movers AND non-movers (133 vs 1,264 visits). If encounter specialty were
--      recorded at visit time, movers' pre-move visits would disagree far more.
--   => encounters.specialty_id follows the provider's CURRENT specialty (+ ~1% noise); it is complete
--      but NOT historical. The only time-of-visit record is encounters.department_id (from 2025-07-01).

SET search_path TO clinical;

-- 1. Encounter specialty vs provider's current specialty, before and after the upgrade.
SELECT CASE WHEN e.admission_date < DATE '2025-07-01' THEN '1 before upgrade' ELSE '2 after upgrade' END AS period,
       count(*)                                                        AS encounters,
       count(*) FILTER (WHERE e.specialty_id = p.specialty_id)         AS same_as_provider,
       count(*) FILTER (WHERE e.specialty_id <> p.specialty_id)        AS differs_from_provider,
       round(100.0 * count(*) FILTER (WHERE e.specialty_id <> p.specialty_id) / count(*), 1) AS pct_differs
FROM   encounters e
JOIN   providers  p USING (provider_id)
GROUP  BY 1
ORDER  BY 1;

-- 2. After the upgrade: does the encounter's specialty match the name of the department it happened in?
SELECT count(*)                                                                    AS encounters,
       count(*) FILTER (WHERE s.specialty_name = d.department_name)                AS specialty_matches_department,
       count(*) FILTER (WHERE s.specialty_name <> d.department_name)               AS specialty_differs_from_department,
       round(100.0 * count(*) FILTER (WHERE s.specialty_name <> d.department_name) / count(*), 1) AS pct_differs
FROM   encounters  e
JOIN   specialties s ON s.specialty_id  = e.specialty_id
JOIN   departments d ON d.department_id = e.department_id;

-- 3. Providers: does the provider's specialty match the name of their CURRENT department?
SELECT count(*)                                                       AS providers,
       count(*) FILTER (WHERE s.specialty_name = d.department_name)   AS specialty_matches_department,
       count(*) FILTER (WHERE s.specialty_name <> d.department_name)  AS specialty_differs_from_department
FROM   providers   p
JOIN   specialties s ON s.specialty_id  = p.specialty_id
JOIN   departments d ON d.department_id = p.department_id;

-- 4. Where encounter and provider specialty disagree: is it concentrated in the 29 movers,
--    or spread across everyone?
WITH movers AS (
    SELECT provider_id
    FROM   encounters
    WHERE  department_id IS NOT NULL
    GROUP  BY provider_id
    HAVING count(DISTINCT department_id) > 1
)
SELECT CASE WHEN m.provider_id IS NOT NULL THEN 'mover' ELSE 'non-mover' END AS provider_group,
       count(DISTINCT e.provider_id)                                         AS providers,
       count(*)                                                              AS encounters,
       count(*) FILTER (WHERE e.specialty_id <> p.specialty_id)              AS specialty_differs,
       round(100.0 * count(*) FILTER (WHERE e.specialty_id <> p.specialty_id) / count(*), 1) AS pct_differs
FROM   encounters e
JOIN   providers  p USING (provider_id)
LEFT   JOIN movers m USING (provider_id)
GROUP  BY 1
ORDER  BY 1;
