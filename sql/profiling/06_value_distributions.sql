-- Value distributions: for low-cardinality text columns, list every value and how often it occurs.
-- The column profile (05) showed how MANY distinct values each column has; this shows WHICH ones,
-- so we can tell inconsistent coding (e.g. 'F' vs 'Female') from legitimate categories.
-- Values are shown in brackets so leading/trailing spaces are visible: [Yeboah ] vs [Yeboah].
--
-- Result (sample data, 2026-12-01):
--   sex: F/f/Female 13,655 | M/m/Male 13,378 | '1'/'2' 6,712 (ambiguous: ISO 5218 says 1=male,
--        but systems differ -> not mapped without confirmation) | U/NULL 6,775
--   icd10: 17 of 20 diagnoses appear with AND without the dot (R07.9 / R079); 1 description per pair
--          -> deterministic fix: normalise to the dotted form. I10, A09, O80 have no dot by standard.
--   cpt: 15 codes, 15 descriptions, clean 1-to-1.
--   discharge_disposition: home 77.9%, home_health 6.9%, transferred 5.9%, against_advice 3.8%,
--          planned_readmission 3.6% (4,961), expired 1.9% (2,690)  -> holes in the readmission rule
--   admission_source includes transfer (11,189)
--   payment_status: paid 39.6%, partially_paid 20.5%, outstanding 20.1%, written_off 19.8%
--   payer_type: NHIS 49.7%, private_insurance 17.1%, self_pay 16.8%, corporate 16.4%; visit_type: 3 clean values

SET search_path TO clinical;

-- 1. Categorical columns
SELECT column_name, '[' || coalesce(value, '<NULL>') || ']' AS value, rows,
       round(100.0 * rows / sum(rows) OVER (PARTITION BY column_name), 1) AS pct
FROM (
              SELECT 'patients.sex'                     AS column_name, sex                   AS value, count(*) AS rows FROM patients   GROUP BY 2
    UNION ALL SELECT 'encounters.visit_type',            visit_type,            count(*) FROM encounters GROUP BY 2
    UNION ALL SELECT 'encounters.admission_source',      admission_source,      count(*) FROM encounters GROUP BY 2
    UNION ALL SELECT 'encounters.discharge_disposition', discharge_disposition, count(*) FROM encounters GROUP BY 2
    UNION ALL SELECT 'billing.payer_type',               payer_type,            count(*) FROM billing    GROUP BY 2
    UNION ALL SELECT 'billing.payment_status',           payment_status,        count(*) FROM billing    GROUP BY 2
) v
ORDER BY column_name, rows DESC;

-- 2. ICD-10: 37 codes but only 20 descriptions. Which codes share a description?
SELECT icd10_description,
       count(DISTINCT icd10_code)                              AS code_variants,
       string_agg(DISTINCT '[' || icd10_code || ']', ' ')      AS codes,
       count(*)                                                AS rows
FROM   diagnoses
GROUP  BY icd10_description
ORDER  BY code_variants DESC, rows DESC;

-- 3. CPT: 15 codes and 15 descriptions. Confirm it is a clean 1-to-1 mapping.
SELECT cpt_code, cpt_description, count(*) AS rows
FROM   procedures
GROUP  BY cpt_code, cpt_description
ORDER  BY cpt_code;
