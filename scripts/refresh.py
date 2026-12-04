"""Refresh the reporting layer: run sql/reporting/02_refresh.sql as one transaction and log it.

What it guarantees:
  - All or nothing. Any error, or a blocking data-quality check, rolls everything back and the
    previous refresh's data stays in place.
  - Only one refresh at a time (a database advisory lock).
  - Every attempt is recorded in ops.refresh_log: running -> success | failed. A refresh whose
    process died is marked 'abandoned' by the next run.

Usage (from the repo root, container running):
  python scripts/refresh.py                  # refresh the 'reporting' database
  python scripts/refresh.py --dbname reporting_test
"""

import argparse
import json
import sys
import time

from common import ROOT, connect, read_env

REFRESH_SQL = ROOT / "sql" / "reporting" / "02_refresh.sql"
LOCK_ID = 4242  # any constant; identifies "a reporting refresh is running"
APP_NAME = "reporting_refresh"  # the refresh session's name in pg_stat_activity (used by the tests)

COUNTED_TABLES = [
    "staging.encounters", "staging.billing", "staging.diagnoses", "staging.procedures",
    "rpt.fact_encounter", "rpt.quarantine_encounter", "rpt.fact_billing", "rpt.quarantine_billing",
    "rpt.bridge_encounter_diagnosis", "rpt.bridge_encounter_procedure", "rpt.dim_provider",
    "rpt.dim_patient", "rpt.agg_visits_month", "rpt.agg_diagnosis_procedure",
    "rpt.agg_readmission_month", "rpt.agg_revenue_month",
]


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dbname", default="reporting")
    args = parser.parse_args()

    env = read_env()
    sql = REFRESH_SQL.read_text()

    with connect(env, args.dbname) as log:
        if not log.execute("SELECT pg_try_advisory_lock(%s)", [LOCK_ID]).fetchone()[0]:
            sys.exit("Another refresh is running; not starting a second one.")
        log.execute("UPDATE ops.refresh_log SET status = 'abandoned', finished_at = now(), "
                    "message = 'process ended before finishing' WHERE status = 'running'")
        refresh_id = log.execute(
            "INSERT INTO ops.refresh_log (status) VALUES ('running') RETURNING refresh_id").fetchone()[0]

        start = time.perf_counter()
        try:
            with connect(env, args.dbname, autocommit=False, application_name=APP_NAME) as work:
                with work.transaction():
                    work.execute("SELECT set_config('ops.refresh_id', %s, true)", [str(refresh_id)])
                    work.execute(sql)
        except Exception as exc:  # report every failure, then exit non-zero
            seconds = time.perf_counter() - start
            log.execute("UPDATE ops.refresh_log SET status = 'failed', finished_at = now(), message = %s "
                        "WHERE refresh_id = %s", [str(exc).strip(), refresh_id])
            print(f"Refresh {refresh_id} FAILED after {seconds:.1f}s; previous data kept.\n  {exc}")
            sys.exit(1)

        seconds = time.perf_counter() - start
        counts = {t: log.execute(f"SELECT count(*) FROM {t}").fetchone()[0] for t in COUNTED_TABLES}
        log.execute("UPDATE ops.refresh_log SET status = 'success', finished_at = now(), row_counts = %s, "
                    "message = %s WHERE refresh_id = %s",
                    [json.dumps(counts), f"{seconds:.1f}s", refresh_id])
        warnings = log.execute("SELECT check_name, round(observed, 3), max_allowed FROM ops.dq_latest "
                               "WHERE NOT passed").fetchall()

    print(f"Refresh {refresh_id} succeeded in {seconds:.1f}s")
    for table, n in counts.items():
        print(f"  {table:34} {n:>12,}")
    for name, observed, limit in warnings:
        print(f"  WARNING data check {name}: {observed} (max {limit})")


if __name__ == "__main__":
    main()
