-- Q2 (baseline, clinical schema as-is): What conditions and treatments go together?
-- Common diagnosis-and-procedure combinations, network-wide.
--
-- Definition used:
--   a "combination" = a diagnosis and a procedure recorded on the SAME encounter.
--   The source has no explicit diagnosis-to-procedure link, so no finer pairing is invented.
--   count = number of DISTINCT encounters with that pair (an encounter counts once per pair).
-- As-is: no cleaning. Known issues that affect this answer and are NOT handled here:
--   F-08 the same diagnosis appears under two code formats (R07.9 / R079), splitting each pair in two;
--        2,100 (x4: 8,400) encounters carry the same diagnosis twice (counted once here thanks to DISTINCT)
--   F-14 multiple "primary" diagnoses (not relevant: all diagnoses are used, not just primary)

SET search_path TO clinical;

SELECT d.icd10_code,
       d.icd10_description,
       p.cpt_code,
       p.cpt_description,
       count(DISTINCT d.encounter_id) AS encounters
FROM   diagnoses  d
JOIN   procedures p USING (encounter_id)
GROUP  BY d.icd10_code, d.icd10_description, p.cpt_code, p.cpt_description
ORDER  BY encounters DESC, d.icd10_code, p.cpt_code;
