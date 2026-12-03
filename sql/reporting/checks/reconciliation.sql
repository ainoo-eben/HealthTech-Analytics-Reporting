-- Reconciliation: source snapshot (staging) -> reporting layer, after a refresh.
-- Every difference must be explained by a known finding; 'unexplained' must be 0 on every line.
-- Run:  docker compose exec db psql -U healthtech -d reporting -f /workspace/sql/reporting/checks/reconciliation.sql

WITH dx AS (
    SELECT count(*)                                                                     AS source_rows,
           count(*) FILTER (WHERE f.encounter_id IS NULL AND q.encounter_id IS NOT NULL)  AS on_duplicate_encounters,
           count(*) FILTER (WHERE f.encounter_id IS NULL AND q.encounter_id IS NULL)      AS no_matching_encounter
    FROM   staging.diagnoses d
    LEFT   JOIN rpt.fact_encounter f       ON f.encounter_id = d.encounter_id
    LEFT   JOIN rpt.quarantine_encounter q ON q.encounter_id = d.encounter_id
),
px AS (
    SELECT count(*)                                                                     AS source_rows,
           count(*) FILTER (WHERE f.encounter_id IS NULL AND q.encounter_id IS NOT NULL)  AS on_duplicate_encounters,
           count(*) FILTER (WHERE f.encounter_id IS NULL AND q.encounter_id IS NULL)      AS no_matching_encounter
    FROM   staging.procedures p
    LEFT   JOIN rpt.fact_encounter f       ON f.encounter_id = p.encounter_id
    LEFT   JOIN rpt.quarantine_encounter q ON q.encounter_id = p.encounter_id
),
lines (sort, item, source, reporting, explained, reason) AS (
    SELECT 1, 'encounters (rows)',
           (SELECT count(*) FROM staging.encounters), (SELECT count(*) FROM rpt.fact_encounter),
           (SELECT count(*) FROM rpt.quarantine_encounter),
           'duplicate encounters moved to rpt.quarantine_encounter (F-09)'
    UNION ALL
    SELECT 2, 'bills (rows)',
           (SELECT count(*) FROM staging.billing), (SELECT count(*) FROM rpt.fact_billing),
           (SELECT count(*) FROM rpt.quarantine_billing),
           'exact duplicate bills moved to rpt.quarantine_billing (F-07)'
    UNION ALL
    SELECT 3, 'charged ($)',
           (SELECT sum(charge_amount) FROM staging.billing), (SELECT sum(charge_amount) FROM rpt.fact_billing),
           (SELECT sum(b.charge_amount) FROM rpt.quarantine_billing q JOIN staging.billing b USING (billing_id)),
           'charges of the duplicate bills (F-07)'
    UNION ALL
    SELECT 4, 'paid ($)',
           (SELECT sum(paid_amount) FROM staging.billing), (SELECT sum(paid_amount) FROM rpt.fact_billing),
           (SELECT sum(b.paid_amount) FROM rpt.quarantine_billing q JOIN staging.billing b USING (billing_id)),
           'payments of the duplicate bills (F-07)'
    UNION ALL
    SELECT 5, 'charged, unattributed ($)',
           (SELECT sum(b.charge_amount) FROM staging.billing b
             WHERE NOT EXISTS (SELECT 1 FROM staging.encounters e WHERE e.encounter_id = b.encounter_id)),
           (SELECT sum(charged) FROM rpt.agg_revenue_month WHERE specialty_key = -1),
           (SELECT coalesce(sum(b.charge_amount), 0) FROM rpt.quarantine_billing q JOIN staging.billing b USING (billing_id)
             WHERE NOT EXISTS (SELECT 1 FROM staging.encounters e WHERE e.encounter_id = b.encounter_id)),
           'kept as Unattributed, not dropped (F-10); explained = duplicate copies among them (F-07)'
    UNION ALL
    SELECT 6, 'diagnosis rows',
           dx.source_rows, (SELECT sum(source_rows) FROM rpt.bridge_encounter_diagnosis),
           dx.on_duplicate_encounters + dx.no_matching_encounter,
           'rows on duplicate encounters: ' || dx.on_duplicate_encounters || '; no matching encounter: ' || dx.no_matching_encounter
    FROM dx
    UNION ALL
    SELECT 7, 'diagnosis links (encounter x code)',
           (SELECT sum(source_rows) FROM rpt.bridge_encounter_diagnosis), (SELECT count(*) FROM rpt.bridge_encounter_diagnosis),
           (SELECT sum(source_rows - 1) FROM rpt.bridge_encounter_diagnosis),
           'same diagnosis recorded twice on one encounter (both code formats), kept once (F-08)'
    UNION ALL
    SELECT 8, 'procedure rows',
           px.source_rows, (SELECT sum(source_rows) FROM rpt.bridge_encounter_procedure),
           px.on_duplicate_encounters + px.no_matching_encounter,
           'rows on duplicate encounters: ' || px.on_duplicate_encounters || '; no matching encounter: ' || px.no_matching_encounter
    FROM px
    UNION ALL
    SELECT 9, 'Q1 summary visits',
           (SELECT count(*) FROM rpt.fact_encounter), (SELECT sum(encounters) FROM rpt.agg_visits_month), 0,
           'summary must equal the fact exactly'
    UNION ALL
    SELECT 10, 'Q4 summary charged ($)',
           (SELECT sum(charge_amount) FROM rpt.fact_billing), (SELECT sum(charged) FROM rpt.agg_revenue_month), 0,
           'summary must equal the fact exactly'
)
SELECT item, source, reporting, explained, source - reporting - explained AS unexplained, reason
FROM   lines
ORDER  BY sort;
