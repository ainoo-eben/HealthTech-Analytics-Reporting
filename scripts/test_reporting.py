"""Reliability tests for the reporting layer. Each prints PASS or FAIL with its evidence.

  1. Idempotent      : two refreshes on an unchanged source give identical results.
  2. Kill mid-way    : killing a refresh mid-transaction leaves the previous data intact; the next run succeeds.
  3. Source untouched: a refresh changes nothing in the clinical database; writing through the link fails.
  4. History (SCD2)  : a provider moving department gets a new history row; past visits keep the old one.
  5. Data gate       : a source that lost 10% of its encounters is refused; the previous data stays.

Tests 4 and 5 change source data, so they run on COPIES (clinical_test, reporting_test), dropped at the end.

Usage (repo root, container running, reporting database refreshed at least once):
  python scripts/test_reporting.py
"""

import datetime as dt
import subprocess
import sys
import time

from common import ROOT, connect, read_env
from refresh import APP_NAME as REFRESH_APP

PY = sys.executable
REFRESH = [PY, str(ROOT / "scripts" / "refresh.py")]
ENV = read_env()
RESULTS = []


def report(name, passed, evidence):
    RESULTS.append(passed)
    print(f"[{'PASS' if passed else 'FAIL'}] {name}\n       {evidence}")


def psql(db, *args):
    """Run psql inside the container (used for the DDL file, which has psql variables)."""
    cmd = ["docker", "compose", "exec", "-T", "db", "psql", "-q", "-U", ENV["POSTGRES_USER"],
           "-d", db, "-v", "ON_ERROR_STOP=1", *args]
    return subprocess.run(cmd, capture_output=True, text=True, check=True, cwd=ROOT)


def refresh(db="reporting"):
    return subprocess.run(REFRESH + ["--dbname", db], capture_output=True, text=True, cwd=ROOT)


def fingerprint(db="reporting"):
    """Counts and checksums of everything a report can read."""
    with connect(ENV, db) as c:
        q = c.execute("""
            SELECT json_build_object(
              'fact_encounter',  (SELECT count(*) || '/' || sum(encounter_id) || '/' || sum(specialty_key)
                                         || '/' || count(*) FILTER (WHERE readmitted_literal) FROM rpt.fact_encounter),
              'fact_billing',    (SELECT count(*) || '/' || sum(charge_amount) || '/' || sum(paid_amount) FROM rpt.fact_billing),
              'bridges',         (SELECT count(*) FROM rpt.bridge_encounter_diagnosis) || '/' ||
                                 (SELECT count(*) FROM rpt.bridge_encounter_procedure),
              'dim_provider',    (SELECT md5(string_agg(t::text, ',' ORDER BY provider_key)) FROM rpt.dim_provider t),
              'agg_visits',      (SELECT md5(string_agg(t::text, ',' ORDER BY specialty_key, month, visit_type)) FROM rpt.agg_visits_month t),
              'agg_pairs',       (SELECT md5(string_agg(t::text, ',' ORDER BY diagnosis_key, procedure_key)) FROM rpt.agg_diagnosis_procedure t),
              'agg_readmission', (SELECT md5(string_agg(t::text, ',' ORDER BY specialty_key, discharge_month, definition_key)) FROM rpt.agg_readmission_month t),
              'agg_revenue',     (SELECT md5(string_agg(t::text, ',' ORDER BY specialty_key, month)) FROM rpt.agg_revenue_month t))""")
        return q.fetchone()[0]


def clinical_state():
    """What a write to the clinical database would change: objects, row counts, write counters."""
    with connect(ENV) as c:
        objects = c.execute("SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
                            "WHERE n.nspname = 'clinical'").fetchone()[0]
        writes = c.execute("SELECT sum(n_tup_ins + n_tup_upd + n_tup_del) FROM pg_stat_user_tables "
                           "WHERE schemaname = 'clinical'").fetchone()[0]
        rows = c.execute("SELECT (SELECT count(*) FROM clinical.encounters) + (SELECT count(*) FROM clinical.billing) "
                         "+ (SELECT count(*) FROM clinical.providers)").fetchone()[0]
    return {"objects": objects, "rows": rows, "writes": int(writes)}


def refresh_backends(c, db, min_seconds=0):
    """Refresh sessions (found by application_name) whose transaction has run at least min_seconds."""
    return c.execute("SELECT count(*) FROM pg_stat_activity WHERE datname = %s AND application_name = %s "
                     "AND xact_start <= now() - make_interval(secs => %s)",
                     [db, REFRESH_APP, min_seconds]).fetchone()[0]


def wait_for(condition, timeout=180, what="condition"):
    start = time.monotonic()
    while time.monotonic() - start < timeout:
        if condition():
            return time.monotonic() - start
        time.sleep(0.5)
    raise RuntimeError(f"timed out waiting for {what}")


def test_idempotent():
    before = fingerprint()
    r = refresh()
    after = fingerprint()
    report("1. Idempotent: refresh twice, identical results",
           r.returncode == 0 and before == after,
           f"refresh exit {r.returncode}; fingerprint identical: {before == after}")


def test_kill_midway():
    before = fingerprint()
    proc = subprocess.Popen(REFRESH, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd=ROOT)
    with connect(ENV, "reporting") as c:
        # kill once the refresh transaction has been writing for 3 s: mid-way at any scale
        # (the shortest refresh, on the sample, takes about 13 s)
        wait_for(lambda: refresh_backends(c, "reporting", 3) > 0 or proc.poll() is not None,
                 what="the refresh transaction to start")
        still_running = proc.poll() is None
        proc.kill()
        waited = wait_for(lambda: refresh_backends(c, "reporting") == 0, what="the server to roll back")
    after = fingerprint()
    r = refresh()
    with connect(ENV, "reporting") as c:
        statuses = [s for (s,) in c.execute("SELECT status FROM ops.refresh_log ORDER BY refresh_id DESC LIMIT 2")]
    report("2. Kill mid-way: previous data intact, next refresh succeeds",
           still_running and before == after and r.returncode == 0 and statuses == ["success", "abandoned"],
           f"killed while running: {still_running}; server rolled back within {waited:.0f}s; "
           f"data unchanged: {before == after}; next refresh exit {r.returncode}; log (newest first): {statuses}")


def test_source_untouched():
    before = clinical_state()
    r = refresh()
    time.sleep(2)                           # statistics counters are flushed asynchronously
    after = clinical_state()
    try:
        with connect(ENV, "reporting") as c:
            c.execute("INSERT INTO src.specialties VALUES (999, 'write test')")
        write_error = "none: the write succeeded"
    except Exception as exc:
        write_error = str(exc).strip().splitlines()[0]
    blocked = "read-only" in write_error or "permission denied" in write_error
    report("3. Source untouched: refresh changes nothing in clinical; writes through the link are refused",
           r.returncode == 0 and before == after and blocked,
           f"clinical before {before}, after {after}; write attempt -> {write_error}")


def test_history_and_gate():
    today = dt.date.today()
    with connect(ENV, "postgres") as c:        # not from healthtech: a template must have no connections
        c.execute("DROP DATABASE IF EXISTS reporting_test")
        c.execute("DROP DATABASE IF EXISTS clinical_test")
        c.execute("CREATE DATABASE clinical_test TEMPLATE healthtech")      # a copy; grants come with it
        c.execute("CREATE DATABASE reporting_test")
    try:
        psql("reporting_test", "-v", "source_db=clinical_test", "-f", "/workspace/sql/reporting/01_schema.sql")
        first = refresh("reporting_test")

        # a provider who never moved, and a department of the same specialty at another hospital
        with connect(ENV, "reporting_test") as c:
            pid, old, new = c.execute("""
                SELECT p.provider_id, p.department_key,
                       (SELECT d2.department_key FROM rpt.dim_department d2
                        WHERE d2.specialty_key = d.specialty_key AND d2.department_key <> d.department_key
                        ORDER BY d2.department_key LIMIT 1)
                FROM   rpt.dim_provider p JOIN rpt.dim_department d USING (department_key)
                WHERE  p.provider_id IN (SELECT provider_id FROM rpt.dim_provider WHERE provider_id IS NOT NULL
                                         GROUP BY provider_id HAVING count(*) = 1)
                ORDER  BY p.provider_id LIMIT 1""").fetchone()
            estimated_before = c.execute("SELECT count(*) FROM rpt.fact_encounter WHERE provider_id = %s "
                                         "AND department_source LIKE 'estimated%%' AND department_key = %s",
                                         [pid, old]).fetchone()[0]
        with connect(ENV, "clinical_test") as c:
            c.execute("UPDATE clinical.providers SET department_id = %s WHERE provider_id = %s", [new, pid])
        second = refresh("reporting_test")
        third = refresh("reporting_test")             # no further change: no new row
        with connect(ENV, "reporting_test") as c:
            rows = c.execute("SELECT department_key, valid_from, valid_to, is_current, change_source "
                             "FROM rpt.dim_provider WHERE provider_id = %s ORDER BY valid_from", [pid]).fetchall()
            estimated_after = c.execute("SELECT count(*) FROM rpt.fact_encounter WHERE provider_id = %s "
                                        "AND department_source LIKE 'estimated%%' AND department_key = %s",
                                        [pid, old]).fetchone()[0]
        ok = (first.returncode == second.returncode == third.returncode == 0 and len(rows) == 2
              and rows[0][0] == old and rows[0][2] == today and not rows[0][3]
              and rows[1][0] == new and rows[1][1] == today and rows[1][3]
              and rows[1][4] == "change detected at refresh"
              and estimated_before == estimated_after > 0)
        report("4. History (SCD2): department change -> new row; past visits keep the old department",
               ok, f"provider {pid} moved {old} -> {new}; rows: {[(r[0], str(r[1]), str(r[2]), r[3]) for r in rows]}; "
                   f"pre-upgrade visits still in dept {old}: {estimated_before} -> {estimated_after}")

        before = fingerprint("reporting_test")
        with connect(ENV, "clinical_test") as c:      # simulate a partial extract
            c.execute("DELETE FROM clinical.encounters WHERE encounter_id % 10 = 0")
        gated = refresh("reporting_test")
        after = fingerprint("reporting_test")
        message = [l for l in gated.stdout.splitlines() if "encounters_drop_pct" in l]
        report("5. Data gate: a source missing 10% of encounters is refused, previous data kept",
               gated.returncode != 0 and "encounters_drop_pct" in gated.stdout and before == after,
               f"refresh exit {gated.returncode}; data unchanged: {before == after}; "
               f"message: {message[-1].strip() if message else ''}")
    finally:
        with connect(ENV, "postgres") as c:
            c.execute("DROP DATABASE IF EXISTS reporting_test WITH (FORCE)")
            c.execute("DROP DATABASE IF EXISTS clinical_test WITH (FORCE)")


if __name__ == "__main__":
    print(f"Reporting layer tests, {dt.datetime.now():%Y-%m-%d %H:%M}\n")
    test_idempotent()
    test_kill_midway()
    test_source_untouched()
    test_history_and_gate()
    print(f"\n{sum(RESULTS)} of {len(RESULTS)} passed")
    sys.exit(0 if all(RESULTS) else 1)
