"""Generate the leadership report in one command: setup, refresh, reconcile, export Q1-Q4.

Starts from "the clinical data is loaded" (schema.sql + load.sql at the chosen scale).
It never loads or changes the clinical data itself.

Steps, stopping at the first failure (every step is safe to re-run):
  1. Pre-flight     .env, container running, clinical data present
  2. Setup          00_admin_setup.sql (read-only login, grants), 01_schema.sql (tables)
  3. Refresh        scripts/refresh.py: one transaction + data-quality gate
  4. Reconcile      checks/reconciliation.sql: every 'unexplained' must be 0
  5. Export         scripts/export_answers.py: Q1-Q4 as CSV in results/answers/<label>/
  6. Summary

Usage (from the repo root):
  python scripts/run_all.py                    # writes results/answers/latest/
  python scripts/run_all.py --label reporting_x4
  python scripts/run_all.py --skip-setup --no-export
"""

import argparse
import subprocess
import sys
import time

from common import ROOT, connect, read_env

CONTAINER = "healthtech-db"
SQL = ROOT / "sql" / "reporting"


def fail(message):
    print(f"\nSTOPPED: {message}")
    sys.exit(1)


def run(cmd):
    """Run a command, stream its output, stop on a non-zero exit."""
    result = subprocess.run(cmd, cwd=ROOT)
    if result.returncode != 0:
        fail(f"'{' '.join(str(c) for c in cmd[:6])} ...' exited with {result.returncode}")


def psql(env, dbname, sql_file):
    """Run a .sql file with psql inside the container (00/01 use psql features: \\gexec, :variables)."""
    # Show warnings and errors only: the "already exists, skipping" notices of a re-run are expected,
    # and query results (-o /dev/null) are not needed. Errors still go to stderr and stop the run.
    run(["docker", "compose", "exec", "-T", "-e", "PGOPTIONS=-c client_min_messages=warning", "db",
         "psql", "-U", env["POSTGRES_USER"], "-d", dbname, "-v", "ON_ERROR_STOP=1", "-q", "-o", "/dev/null",
         "-f", f"/workspace/{sql_file.relative_to(ROOT).as_posix()}"])


def preflight():
    if not (ROOT / ".env").exists():
        fail("no .env file. Copy .env.example to .env and set a password.")
    env = read_env()
    state = subprocess.run(["docker", "inspect", "-f", "{{.State.Running}}", CONTAINER],
                           capture_output=True, text=True)
    if state.stdout.strip() != "true":
        fail(f"container {CONTAINER} is not running. Start it with: docker compose up -d")
    try:
        with connect(env) as conn:
            loaded = conn.execute("SELECT to_regclass('clinical.encounters') IS NOT NULL").fetchone()[0]
            rows = conn.execute("SELECT count(*) FROM clinical.encounters").fetchone()[0] if loaded else 0
    except Exception as exc:
        fail(f"cannot connect to the clinical database: {exc}")
    if rows == 0:
        fail("clinical data is not loaded. Run schema.sql and load.sql first (see README, Reproduce).")
    print(f"  clinical.encounters: {rows:,} rows")
    return env


def reconcile(env):
    sql = (SQL / "checks" / "reconciliation.sql").read_text()
    with connect(env, "reporting") as conn:
        lines = conn.execute(sql).fetchall()
    bad = [line for line in lines if line[4] != 0]
    for item, source, reporting, explained, unexplained, _ in lines:
        mark = "ok " if unexplained == 0 else "BAD"
        print(f"  {mark} {item:36} unexplained = {unexplained}")
    if bad:
        fail(f"{len(bad)} reconciliation line(s) do not add up; report not exported.")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--label", default="latest", help="output folder under results/answers/")
    parser.add_argument("--skip-setup", action="store_true", help="skip 00_admin_setup and 01_schema")
    parser.add_argument("--no-export", action="store_true", help="stop after reconciliation")
    args = parser.parse_args()
    sys.stdout.reconfigure(line_buffering=True)  # keep our lines in order with the subprocesses' output

    timings = {}

    def step(name, func):
        print(f"\n== {name}")
        start = time.perf_counter()
        result = func()
        timings[name] = time.perf_counter() - start
        return result

    env = step("1. Pre-flight", preflight)
    if not args.skip_setup:
        step("2. Setup", lambda: (psql(env, env["POSTGRES_DB"], SQL / "00_admin_setup.sql"),
                                  psql(env, "reporting", SQL / "01_schema.sql")))
    step("3. Refresh", lambda: run([sys.executable, ROOT / "scripts" / "refresh.py"]))
    step("4. Reconcile", lambda: reconcile(env))
    out = ROOT / "results" / "answers" / args.label
    if not args.no_export:
        step("5. Export", lambda: run([sys.executable, ROOT / "scripts" / "export_answers.py",
                                       "--queries", "sql/reporting/queries/q*.sql", "--dbname", "reporting",
                                       "--search-path", "rpt", "--out", out]))
        csvs = sorted(out.glob("q*.csv"))
        empty = [p.name for p in csvs if len(p.read_text(encoding="utf-8").splitlines()) < 2]
        if len(csvs) < 4 or empty:
            fail(f"expected 4 non-empty CSVs in {out}; got {len(csvs)}, empty: {empty}")

    print("\n== 6. Summary")
    for name, seconds in timings.items():
        print(f"  {name:16} {seconds:7.1f}s")
    print(f"  {'total':16} {sum(timings.values()):7.1f}s")
    if not args.no_export:
        print(f"  Report: {out.relative_to(ROOT).as_posix()}/q1..q4 *.csv")


if __name__ == "__main__":
    main()
