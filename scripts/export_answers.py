"""Run each query file once and save its answer as CSV, for correctness comparison.

Usage:
  python scripts/export_answers.py --queries "sql/reporting/queries/q*.sql" \
         --dbname reporting --search-path rpt --out results/answers/reporting_x4
"""

import argparse
import csv
import glob
from pathlib import Path

from common import connect, read_env


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--queries", required=True)
    parser.add_argument("--dbname", default=None)
    parser.add_argument("--search-path", default="clinical")
    parser.add_argument("--out", required=True)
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
                writer.writerow([c.name for c in cur.description])
                writer.writerows(rows)
            print(f"{target}: {len(rows)} rows")


if __name__ == "__main__":
    main()
