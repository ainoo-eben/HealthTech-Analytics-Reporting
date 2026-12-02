-- Provider movers: what do the 29 providers with two departments after the upgrade look like?
-- Three stories to tell apart:
--   a) transfer with a handover period -> switching clusters in a short window, then settles
--   b) working in two places at once   -> switching spans the whole period (e.g. two hospitals)
--   c) entry errors                    -> a few stray visits in the "other" department
-- Context (09_provider_department_history.sql): cut-over 2025-07-01; 29 movers; all have an odd
-- number of switches (1 to 43) between exactly two departments, except provider 3001 (28).
--
-- Result (sample data, 2026-12-02; 58 rows = 29 movers x 2 departments):
--   - current department = last observed department for all 29 -> providers.department_id is a
--     reliable CURRENT value; only the past is missing.
--   - every mover: old department -> overlap period (visits alternate) -> new department.
--     overlap 0 days: 2 | 6-64 days: 8 (handover) | 72-326 days: 19 (working in both for months)
--   - no mover has only a handful of stray visits in one department -> not entry errors.
--   - 14 moved hospital within the same department type; 15 changed department type,
--     some clinically implausible (Psychiatry -> Obstetrics, Cardiology -> Obstetrics)
--     -> department may not equal specialty; check specialty consistency next.
--   Design consequence: one-department-at-a-time SCD2 cannot represent months of overlap.

SET search_path TO clinical;

WITH post AS (
    SELECT e.provider_id, e.department_id, e.admission_date, e.encounter_id,
           LAG(e.department_id) OVER (PARTITION BY e.provider_id ORDER BY e.admission_date, e.encounter_id) AS prev_dept
    FROM   encounters e
    JOIN   providers p USING (provider_id)
    WHERE  e.department_id IS NOT NULL
),
movers AS (
    SELECT provider_id
    FROM   post
    GROUP  BY provider_id
    HAVING count(DISTINCT department_id) > 1
),
per_dept AS (
    -- one row per mover per department: when and how often they appear there
    SELECT po.provider_id,
           po.department_id,
           count(*)               AS visits,
           min(po.admission_date) AS first_seen,
           max(po.admission_date) AS last_seen
    FROM   post po
    JOIN   movers m USING (provider_id)
    GROUP  BY po.provider_id, po.department_id
),
switch_window AS (
    -- first and last date on which a department switch happened
    SELECT po.provider_id,
           count(*)               AS switches,
           min(po.admission_date) AS first_switch,
           max(po.admission_date) AS last_switch
    FROM   post po
    JOIN   movers m USING (provider_id)
    WHERE  po.prev_dept IS NOT NULL AND po.department_id <> po.prev_dept
    GROUP  BY po.provider_id
),
last_dept AS (
    SELECT DISTINCT ON (provider_id) provider_id, department_id AS last_observed_dept
    FROM   post
    ORDER  BY provider_id, admission_date DESC, encounter_id DESC
)
SELECT pd.provider_id,
       d.department_name,
       d.hospital_name,
       pd.visits,
       pd.first_seen,
       pd.last_seen,
       (pd.department_id = pr.department_id)       AS is_current_dept,
       (pd.department_id = ld.last_observed_dept)  AS is_last_observed,
       sw.switches,
       sw.first_switch,
       sw.last_switch,
       sw.last_switch - sw.first_switch            AS switching_days
FROM   per_dept pd
JOIN   departments  d  ON d.department_id  = pd.department_id
JOIN   providers    pr ON pr.provider_id   = pd.provider_id
JOIN   switch_window sw ON sw.provider_id  = pd.provider_id
JOIN   last_dept    ld ON ld.provider_id   = pd.provider_id
ORDER  BY sw.switches, pd.provider_id, pd.first_seen;
