-- Duplicates and multiplicity: is the same real-world thing recorded more than once?
-- Q1 counts distinct patients, Q3 links a patient's visits, Q4 sums bills, Q2 counts
-- diagnosis-procedure pairs. Duplicates inflate or split all four.
--
-- Result (sample data, 2026-12-02):
--   1. patients: 462 name+DOB groups, 925 ids, 463 extra (max 3 per person).
--      Chance collisions expected ~8-9 (2,800 name combos x ~34k DOB days vs ~821M pairs) -> ~50x chance: real duplicates.
--   2. encounters: 262 duplicate groups, 262 extra (same patient, provider, type, date).
--   3. bills: 421 encounters with 2 bills; 420 are exact copies (amount, date, payer).
--   4. duplicate bill copies: 420 extra rows, 872,820.60 charged, 596,784.22 paid.
--   5. amounts (typed): charge -23,317.01 .. 49,438.13 (text min/max in 05 was wrong, as warned);
--      141 charges <= 0; 577 paid > charged; 'paid' status but paid <> charge: 36,354 (likely agreed insurer rates);
--      'outstanding' with a payment: 22,583 -> payment_status semantics unreliable, use amounts.
--   6. primary dx per encounter: 0 -> 2,806 (encounters with no diagnoses); 1 -> 134,367; 2 -> 1,513; 3 -> 2.
--   7. same diagnosis twice on one encounter after removing the dot: 2,100 encounters (2,100 extra rows).

SET search_path TO clinical;

-- 1. Possible duplicate patients: same name (ignoring case and spaces) + same date of birth, different IDs.
WITH norm AS (
    SELECT patient_id,
           lower(btrim(first_name)) AS fn,
           lower(btrim(last_name))  AS ln,
           date_of_birth
    FROM   patients
),
groups AS (
    SELECT fn, ln, date_of_birth, count(*) AS ids
    FROM   norm
    GROUP  BY fn, ln, date_of_birth
    HAVING count(*) > 1
)
SELECT count(*)            AS duplicate_groups,
       sum(ids)            AS patient_ids_involved,
       sum(ids) - count(*) AS extra_ids,
       max(ids)            AS max_ids_per_person
FROM   groups;

-- 2. Possible duplicate encounters: same patient, provider, visit type and admission date, different IDs.
SELECT count(*)            AS duplicate_groups,
       sum(n)              AS encounters_involved,
       sum(n) - count(*)   AS extra_encounters
FROM (
    SELECT patient_id, provider_id, visit_type, admission_date, count(*) AS n
    FROM   encounters
    GROUP  BY patient_id, provider_id, visit_type, admission_date
    HAVING count(*) > 1
) d;

-- 3. Bills per encounter: are the 421 extra bills split billing or exact duplicates?
WITH per_enc AS (
    SELECT encounter_id,
           count(*)                                                    AS bills,
           count(DISTINCT (charge_amount, billed_at, payer_type))      AS distinct_bills
    FROM   billing
    GROUP  BY encounter_id
)
SELECT bills                                         AS bills_per_encounter,
       count(*)                                      AS encounters,
       count(*) FILTER (WHERE distinct_bills < bills) AS with_exact_duplicates
FROM   per_enc
GROUP  BY bills
ORDER  BY bills;

-- 4. Money on exact duplicate bills (same encounter, amount, date, payer), counting each extra copy.
SELECT count(*)            AS extra_copies,
       sum(charge_amount)  AS extra_charged,
       sum(paid_amount)    AS extra_paid
FROM (
    SELECT charge_amount, paid_amount,
           row_number() OVER (PARTITION BY encounter_id, charge_amount, billed_at, payer_type ORDER BY billing_id) AS copy_no
    FROM   billing
) b
WHERE copy_no > 1;

-- 5. Amount sanity (typed, unlike the text min/max in the column profile).
SELECT min(charge_amount)                                   AS min_charge,
       max(charge_amount)                                   AS max_charge,
       count(*) FILTER (WHERE charge_amount <= 0)           AS charge_zero_or_negative,
       count(*) FILTER (WHERE paid_amount < 0)              AS paid_negative,
       count(*) FILTER (WHERE paid_amount > charge_amount)  AS paid_more_than_charged,
       count(*) FILTER (WHERE payment_status = 'paid'        AND paid_amount <> charge_amount) AS paid_status_but_not_full,
       count(*) FILTER (WHERE payment_status = 'outstanding' AND paid_amount > 0)              AS outstanding_but_has_payment
FROM   billing;

-- 6. Primary diagnosis per encounter: each encounter should have exactly one.
SELECT primaries_per_encounter, count(*) AS encounters
FROM (
    SELECT e.encounter_id, count(d.diagnosis_id) FILTER (WHERE d.is_primary) AS primaries_per_encounter
    FROM   encounters e
    LEFT   JOIN diagnoses d USING (encounter_id)
    GROUP  BY e.encounter_id
) x
GROUP  BY primaries_per_encounter
ORDER  BY primaries_per_encounter;

-- 7. Same diagnosis recorded twice on one encounter once the dot variants are normalised.
SELECT count(*) AS duplicate_pairs, sum(n - 1) AS extra_rows
FROM (
    SELECT encounter_id, replace(icd10_code, '.', '') AS code_norm, count(*) AS n
    FROM   diagnoses
    GROUP  BY encounter_id, replace(icd10_code, '.', '')
    HAVING count(*) > 1
) x;
