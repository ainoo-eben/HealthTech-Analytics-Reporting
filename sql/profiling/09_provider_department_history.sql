-- Provider department history: how much of it can be recovered from the data?
-- providers.department_id holds only the CURRENT department (moves overwrite it).
-- encounters.department_id was added in a system upgrade partway through the window
-- and records the department AT THE TIME of each visit -> the main evidence.
-- Only encounters whose provider exists are used (orphan providers cannot be traced).
--
-- Result (sample data, 2026-12-02):
--   1. clean cut-over on 2025-07-01: 0% with department Sep 2024..Jun 2025 (10 months),
--      100% Jul 2025..Aug 2026 (14 months). No gradual rollout.
--   2. after the upgrade: 289 providers in 1 department, 29 in 2; every provider has post-upgrade visits.
--   3. 3,649 of 81,106 post-upgrade visits (4.5%) were in a department different from the provider's
--      CURRENT one; all belong to the 29 movers.
--   4. switches among the 29: 2 providers with 1 switch (clean transfer); 27 with 3..43 switches
--      between the same two departments. 28 of 29 have an ODD count (end in a different department
--      than they started); provider 3001 has 28 (even: left and returned) -> net moves, not noise.

SET search_path TO clinical;

-- 1. When was the upgrade? Share of encounters with a department, by admission month.
--    One clean jump = single cut-over date; a gradual rise = uneven rollout.
SELECT date_trunc('month', admission_date)::date                         AS month,
       count(*)                                                          AS encounters,
       count(department_id)                                              AS with_department,
       round(100.0 * count(department_id) / count(*), 1)                 AS pct_with_department,
       min(admission_date) FILTER (WHERE department_id IS NOT NULL)      AS first_dated_with_dept,
       max(admission_date) FILTER (WHERE department_id IS NULL)          AS last_dated_without_dept
FROM   encounters
GROUP  BY 1
ORDER  BY 1;

-- 2. After the upgrade: how many departments did each provider work in?
WITH post AS (
    SELECT e.provider_id, e.department_id, e.admission_date
    FROM   encounters e
    JOIN   providers p USING (provider_id)
    WHERE  e.department_id IS NOT NULL
),
per_provider AS (
    SELECT provider_id, count(DISTINCT department_id) AS departments_seen
    FROM   post
    GROUP  BY provider_id
)
SELECT departments_seen,
       count(*) AS providers
FROM   per_provider
GROUP  BY departments_seen
UNION ALL
SELECT NULL, (SELECT count(*) FROM providers p
              WHERE NOT EXISTS (SELECT 1 FROM post WHERE post.provider_id = p.provider_id))  -- no post-upgrade visits
ORDER  BY 1 NULLS LAST;

-- 3. How often does the department AT THE TIME differ from the provider's CURRENT department?
--    = how wrong a historical report is today if it uses providers.department_id.
SELECT count(*)                                                          AS encounters_with_dept,
       count(*) FILTER (WHERE e.department_id = p.department_id)         AS same_as_current,
       count(*) FILTER (WHERE e.department_id <> p.department_id)        AS differs_from_current,
       round(100.0 * count(*) FILTER (WHERE e.department_id <> p.department_id) / count(*), 1) AS pct_differs,
       count(DISTINCT e.provider_id) FILTER (WHERE e.department_id <> p.department_id)        AS providers_affected
FROM   encounters e
JOIN   providers p USING (provider_id)
WHERE  e.department_id IS NOT NULL;

-- 4. Do the moves look like real transfers (A,A,A,B,B) or noise (A,B,A,B)?
--    Count department switches per provider in date order, after the upgrade.
WITH seq AS (
    SELECT e.provider_id,
           e.department_id,
           LAG(e.department_id) OVER (PARTITION BY e.provider_id ORDER BY e.admission_date, e.encounter_id) AS prev_dept
    FROM   encounters e
    JOIN   providers p USING (provider_id)
    WHERE  e.department_id IS NOT NULL
),
switches AS (
    SELECT provider_id,
           count(*) FILTER (WHERE prev_dept IS NOT NULL AND department_id <> prev_dept) AS switches,
           count(DISTINCT department_id)                                               AS departments_seen
    FROM   seq
    GROUP  BY provider_id
)
SELECT departments_seen,
       switches,
       count(*) AS providers
FROM   switches
WHERE  departments_seen > 1
GROUP  BY departments_seen, switches
ORDER  BY departments_seen, switches;
