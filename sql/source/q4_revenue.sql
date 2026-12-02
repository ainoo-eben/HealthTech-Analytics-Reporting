-- Q4 (baseline, clinical schema as-is): Where does the money come from?
-- Revenue by specialty by month, from billing.
--
-- Definition used:
--   revenue  = shown two ways, because the definition is still open (F-11):
--              charged = sum(charge_amount), paid = sum(paid_amount)
--   month    = month of billed_at (when the revenue is recorded)
--   specialty= specialty stored on the bill's encounter
--   bills with no matching encounter are kept as 'Unattributed' (never dropped silently, F-10)
-- As-is: no cleaning. Known issues that affect this answer and are NOT handled here:
--   F-07 duplicate bills are summed twice;  F-11 negative charges and overpayments included
--   F-05 specialty is the provider's current one

SET search_path TO clinical;

SELECT coalesce(s.specialty_name, 'Unattributed (no matching encounter)') AS specialty,
       date_trunc('month', b.billed_at)::date                             AS month,
       count(*)                                                           AS bills,
       sum(b.charge_amount)                                               AS charged,
       sum(b.paid_amount)                                                 AS paid
FROM   billing b
LEFT   JOIN encounters  e ON e.encounter_id = b.encounter_id
LEFT   JOIN specialties s ON s.specialty_id = e.specialty_id
GROUP  BY 1, 2
ORDER  BY 1, 2;
