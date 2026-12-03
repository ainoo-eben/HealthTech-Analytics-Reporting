-- Q2 (reporting layer): What conditions and treatments go together?
-- Reads the pre-computed summary rpt.agg_diagnosis_procedure (300 rows), built from the two bridge tables.
--
-- Differences from the source answer, all deliberate:
--   ICD-10 codes normalised to the dotted form, so each combination appears once, not split in two (F-08)
--   a diagnosis recorded twice on the same encounter counts once (F-08)
--   duplicate encounters are not counted (F-09)
-- Same definition: a combination = a diagnosis and a procedure on the same encounter, counted once per encounter.

SET search_path TO rpt;

SELECT a.diagnosis_key AS icd10_code,
       d.icd10_description,
       a.procedure_key AS cpt_code,
       p.cpt_description,
       a.encounters
FROM   agg_diagnosis_procedure a
JOIN   dim_diagnosis d USING (diagnosis_key)
JOIN   dim_procedure p USING (procedure_key)
ORDER  BY a.encounters DESC, a.diagnosis_key, a.procedure_key;
