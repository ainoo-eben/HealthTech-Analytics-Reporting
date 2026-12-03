"""Time Q1-Q4 the same way every time, so before/after numbers are comparable.

Method (one measurement per query):
  1. Cold run: restart Postgres (clears its own cache) and drop the Linux VM's
     file cache (so data is read from disk), then run the query once.
  2. Warm runs: run the query N more times with everything cached.
  3. Plan: run EXPLAIN (ANALYZE, BUFFERS) once and save it, to explain *why*.

The timer is on the client: from sending the query to receiving the last row.
That is what a person waiting in a meeting experiences.

Usage (from the repo root, with the container running):
  python scripts/benchmark.py --label source_x4 --queries "sql/source/q*.sql"
  python scripts/benchmark.py --label reporting_x4 --queries "sql/reporting/queries/q*.sql"          --dbname reporting --search-path rpt
"""

import argparse
import csv
import datetime as dt
import glob
import math
import os
import statistics
import subprocess
import time
from pathlib import Path

import psycopg

from common import connect as common_connect, read_env

CONTAINER = "healthtech-db"


TARGET = {"dbname": None, "search_path": "clinical"}  # set from the command line


def connect(env):
    """Open a connection to the database and schema being measured."""
    return common_connect(env, TARGET["dbname"], TARGET["search_path"])


def load_query(path):
    """Return the query text without the SET line and the final semicolon.

    The search_path is set on the connection instead, so the same text can be
    prefixed with EXPLAIN.
    """
    lines = [l for l in Path(path).read_text().splitlines()
             if not l.strip().upper().startswith("SET SEARCH_PATH")]
    return "\n".join(lines).strip().rstrip(";")


def wait_until_ready(env, timeout=120):
    """After a restart, wait until Postgres accepts connections."""
    start = time.monotonic()
    while time.monotonic() - start < timeout:
        try:
            with connect(env) as conn:
                conn.execute("SELECT 1")
            return
        except psycopg.OperationalError:
            time.sleep(1)
    raise RuntimeError("Postgres did not come back after restart")


def make_cold(env):
    """Restart Postgres and drop the VM file cache. Returns how cold we got."""
    subprocess.run(["docker", "restart", CONTAINER], check=True,
                   capture_output=True)
    dropped = subprocess.run(
        ["docker", "run", "--rm", "--privileged", "alpine:3",
         "sh", "-c", "sync && echo 3 > /proc/sys/vm/drop_caches"],
        capture_output=True,
    ).returncode == 0
    wait_until_ready(env)
    return "restart+drop_caches" if dropped else "restart only"


def run_once(env, sql):
    """Time one execution, client side, including fetching every row."""
    with connect(env) as conn:
        start = time.perf_counter()
        rows = conn.execute(sql).fetchall()
        elapsed = time.perf_counter() - start
    return elapsed, len(rows)


def explain(env, sql):
    """Return the EXPLAIN (ANALYZE, BUFFERS) plan as text."""
    with connect(env) as conn:
        plan = conn.execute("EXPLAIN (ANALYZE, BUFFERS)\n" + sql).fetchall()
    return "\n".join(r[0] for r in plan)


def nearest_rank(values, pct):
    """Percentile by nearest rank: an actual measured value, never invented."""
    ordered = sorted(values)
    return ordered[max(0, math.ceil(pct / 100 * len(ordered)) - 1)]


def environment_facts(env):
    """Record what the numbers were measured on."""
    with connect(env) as conn:
        version = conn.execute("SELECT version()").fetchone()[0]
        settings = conn.execute(
            "SELECT name, setting, unit FROM pg_settings WHERE name IN "
            "('shared_buffers','work_mem','effective_cache_size',"
            "'max_parallel_workers_per_gather') ORDER BY name").fetchall()
        schema = TARGET["search_path"]
        size = conn.execute(
            "SELECT pg_size_pretty(sum(pg_total_relation_size(c.oid))) "
            "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
            "WHERE n.nspname = %s AND c.relkind = 'r'", [schema]).fetchone()[0]
        dbname = conn.info.dbname
    lines = [f"- {version}", f"- database: {dbname}, schema measured: {schema} ({size})"]
    lines += [f"- {n} = {s}{(' ' + u) if u else ''}" for n, s, u in settings]
    return lines


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--label", required=True,
                        help="name of this measurement, e.g. source_x4")
    parser.add_argument("--queries", default="sql/source/q*.sql")
    parser.add_argument("--warm", type=int, default=10,
                        help="number of warm runs per query")
    parser.add_argument("--no-cold", action="store_true",
                        help="skip the cold run (quick checks only)")
    parser.add_argument("--out", default="results")
    parser.add_argument("--dbname", default=None, help="default: POSTGRES_DB from .env")
    parser.add_argument("--search-path", default="clinical")
    args = parser.parse_args()
    TARGET.update(dbname=args.dbname, search_path=args.search_path)

    env = read_env()
    files = sorted(glob.glob(args.queries))
    if not files:
        raise SystemExit(f"No query files match {args.queries}")

    timings_dir = Path(args.out, "timings")
    plans_dir = Path(args.out, "plans", args.label)
    timings_dir.mkdir(parents=True, exist_ok=True)
    plans_dir.mkdir(parents=True, exist_ok=True)

    # Fresh planner statistics, as autovacuum would keep them in production.
    with connect(env) as conn:
        conn.execute("ANALYZE")

    raw_rows, summary = [], []
    for path in files:
        name = Path(path).stem
        sql = load_query(path)
        print(f"{name}: ", end="", flush=True)

        cold_s, coldness = None, "skipped"
        if not args.no_cold:
            coldness = make_cold(env)
            cold_s, n_rows = run_once(env, sql)
            raw_rows.append([name, "cold", 1, f"{cold_s:.4f}", n_rows])
            print(f"cold {cold_s:.3f}s ({coldness}); ", end="", flush=True)

        warm = []
        for i in range(1, args.warm + 1):
            seconds, n_rows = run_once(env, sql)
            warm.append(seconds)
            raw_rows.append([name, "warm", i, f"{seconds:.4f}", n_rows])

        (plans_dir / f"{name}.txt").write_text(explain(env, sql))

        row = {
            "query": name, "rows": n_rows, "coldness": coldness,
            "cold": cold_s, "median": statistics.median(warm),
            "p95": nearest_rank(warm, 95), "worst": max(warm),
        }
        summary.append(row)
        print(f"warm median {row['median']:.3f}s, worst {row['worst']:.3f}s")

    stamp = dt.datetime.now().strftime("%Y-%m-%d %H:%M")
    with open(timings_dir / f"{args.label}_runs.csv", "w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["query", "kind", "run", "seconds", "rows"])
        writer.writerows(raw_rows)

    fmt = lambda s: "n/a" if s is None else f"{s:.4f}"
    md = [f"# Timings: {args.label}", "", f"Measured {stamp}.", "",
          "## Environment", *environment_facts(env), "",
          "## Method",
          "- Client-side timer: query sent -> last row received (psycopg, localhost).",
          f"- 1 cold run (see 'Cold' column) then {args.warm} warm runs per query.",
          "- p95 is nearest-rank: with 10 runs it equals the worst run.",
          f"- Plans: results/plans/{args.label}/", "",
          "## Results (seconds)",
          "| Query | Rows | Cold | Cold means | Warm median | Warm p95 | Warm worst |",
          "|---|---|---|---|---|---|---|"]
    md += [f"| {r['query']} | {r['rows']} | {fmt(r['cold'])} | {r['coldness']} "
           f"| {fmt(r['median'])} | {fmt(r['p95'])} | {fmt(r['worst'])} |"
           for r in summary]
    (timings_dir / f"{args.label}.md").write_text("\n".join(md) + "\n")
    print(f"Saved {timings_dir / (args.label + '.md')} and plans in {plans_dir}")


if __name__ == "__main__":
    main()
