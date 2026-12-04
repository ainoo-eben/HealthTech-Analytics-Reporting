"""Run each query file once and save its answer as CSV, for correctness comparison.

Small-number suppression: a count of people, visits or bills between 1 and MIN_COUNT - 1 is
written as "<MIN_COUNT", so no exported group can single out a few patients. Amounts and rates
are kept as they are; the totals still reconcile.

Usage:
  python scripts/export_answers.py --queries "sql/reporting/queries/q*.sql" \
         --dbname reporting --search-path rpt --out results/answers/reporting_x4
"""

import argparse
import csv
import glob
from pathlib import Path

from common import connect, read_env

MIN_COUNT = 11
COUNT_COLUMNS = {"encounters", "distinct_patients", "distinct_persons", "patients", "bills",
                 "eligible_discharges", "index_discharges", "readmitted"}


def suppress(row, names, min_count):
    """Replace small counts (1 .. min_count - 1) with '<min_count'."""
    return [f"<{min_count}" if n in COUNT_COLUMNS and v is not None and 0 < v < min_count else v
            for n, v in zip(names, row)]


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--queries", required=True)
    parser.add_argument("--dbname", default=None)
    parser.add_argument("--search-path", default="clinical")
    parser.add_argument("--out", required=True)
    parser.add_argument("--min-count", type=int, default=MIN_COUNT,
                        help="suppress counts below this (default 11; 0 turns suppression off)")
    args = parser.parse_args()

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    env = read_env()
    with connect(env, args.dbname, args.search_path) as conn:
        for path in sorted(glob.glob(args.queries)):
            sql = "\n".join(line for line in Path(path).read_text().splitlines()
                            if not line.strip().upper().startswith("SET SEARCH_PATH"))
            cur = conn.execute(sql)
            rows = cur.fetchall()
            target = out / (Path(path).stem + ".csv")
            with open(target, "w", newline="", encoding="utf-8") as f:
                writer = csv.writer(f)
                names = [c.name for c in cur.description]
                writer.writerow(names)
                out_rows = [suppress(r, names, args.min_count) for r in rows]
                writer.writerows(out_rows)
            suppressed = sum(row.count(f"<{args.min_count}") for row in out_rows)
            print(f"{target}: {len(rows)} rows" + (f", {suppressed} small counts suppressed" if suppressed else ""))


if __name__ == "__main__":
    main()
