"""Grow the HealthTech clinical extract to a size where a slow design shows.

Method: copy whole patient histories onto other existing patients.
  - Dimension tables (specialties, departments, providers, patients) are copied
    unchanged: the sample already has real-size patient and provider counts
    (~40k patients, ~318 providers, as in the brief).
  - Fact tables (encounters, diagnoses, procedures, billing) are written
    `factor` times. Copy 0 is the original data, unchanged.
  - In copy k, each real patient's entire visit history is reassigned to a
    different existing patient. Dates and providers are kept. Every copied row
    gets a new ID (original ID + k * ID_OFFSET), and diagnoses, procedures and
    bills follow their encounter through the same offset.

Why this keeps "the same kinds of problems" at the same rate:
  - Missing-patient IDs (not in patients.csv) are shifted by the copy offset, not
    reassigned to real patients -> they stay orphans, and copies do not duplicate
    the original visit (each copy belongs to a different missing patient).
  - Orphan bills point to non-existent encounter IDs; offset, they still do.
  - Duplicate visits / bills / diagnoses belong to one patient or encounter, so
    both members of a duplicate move together and stay duplicates.
  - Dates are unchanged -> the 2025-07-01 department cut-over, negative stays,
    open encounters and the 2024-09..2026-08 window are preserved exactly.
  - Providers are unchanged -> department moves keep their dates.

Reassignment: real patient IDs are shuffled once (fixed seed) into a cycle;
copy k maps the patient at cycle position j to the patient at position j + k.
So no patient receives its own history (no fake duplicates), and no patient
receives the same history twice across copies (for factor <= number of patients).

Output: <out>/x<factor>/data/*.csv, laid out so the GIVEN load.sql can be run
unchanged from <out>/x<factor>/ (it reads data/*.csv relative to where it runs).

Usage:
    python scripts/scale_up.py                 # default factor 4
    python scripts/scale_up.py --factor 12     # 3x the default
    python scripts/scale_up.py --factor 1      # identity copy (sanity check)
"""

import argparse
import csv
import random
import shutil
from pathlib import Path

ID_OFFSET = 10_000_000  # copy k adds k * ID_OFFSET; keeps IDs unique and within integer range up to k = 200

DIMENSION_FILES = ["specialties.csv", "departments.csv", "providers.csv", "patients.csv"]

# fact file -> (its own ID column, encounter reference column or None)
FACT_FILES = {
    "encounters.csv": ("encounter_id", None),
    "diagnoses.csv": ("diagnosis_id", "encounter_id"),
    "procedures.csv": ("procedure_id", "encounter_id"),
    "billing.csv": ("billing_id", "encounter_id"),
}


def build_patient_cycle(patients_csv: Path, seed: int) -> list[str]:
    """Real patient IDs in one shuffled order, used as a cycle for reassignment."""
    with patients_csv.open(newline="", encoding="utf-8") as f:
        ids = [row["patient_id"] for row in csv.DictReader(f)]
    random.Random(seed).shuffle(ids)
    return ids


def patient_mapping(cycle: list[str], k: int) -> dict[str, str]:
    """Copy k: patient at cycle position j -> patient at position (j + k) mod n."""
    n = len(cycle)
    return {cycle[j]: cycle[(j + k) % n] for j in range(n)}


def scale_fact_file(src: Path, dst: Path, factor: int, id_col: str, enc_col: str | None,
                    cycle: list[str]) -> int:
    """Write `factor` copies of one fact file. Returns rows written."""
    written = 0
    with dst.open("w", newline="", encoding="utf-8") as out:
        writer = None
        for k in range(factor):
            mapping = patient_mapping(cycle, k) if (k > 0 and src.name == "encounters.csv") else None
            with src.open(newline="", encoding="utf-8") as f:
                reader = csv.DictReader(f)
                if writer is None:
                    # the source fact CSVs use Windows line endings; match them so a
                    # factor-1 run is byte-identical to the original files
                    writer = csv.DictWriter(out, fieldnames=reader.fieldnames, lineterminator="\r\n")
                    writer.writeheader()
                for row in reader:
                    if k > 0:
                        row[id_col] = str(int(row[id_col]) + k * ID_OFFSET)
                        if enc_col:
                            row[enc_col] = str(int(row[enc_col]) + k * ID_OFFSET)
                        if mapping is not None:
                            pid = row["patient_id"]
                            if pid in mapping:
                                row["patient_id"] = mapping[pid]
                            else:
                                # orphan patient ID (not in patients.csv): shift it like the other IDs,
                                # so it stays an orphan but each copy belongs to a different missing
                                # patient. Keeping it unchanged would make every copy an exact
                                # duplicate of the original visit (caught by the scale fingerprint).
                                row["patient_id"] = str(int(pid) + k * ID_OFFSET)
                    writer.writerow(row)
                    written += 1
    return written


def main() -> None:
    parser = argparse.ArgumentParser(description="Scale up the HealthTech clinical extract.")
    parser.add_argument("--factor", type=int, default=4, help="number of copies of the fact tables (default 4)")
    parser.add_argument("--seed", type=int, default=42, help="random seed for patient reassignment (default 42)")
    parser.add_argument("--src", type=Path, default=Path("data"), help="folder with the sample CSVs")
    parser.add_argument("--out", type=Path, default=Path("data/scaled"), help="output root folder")
    args = parser.parse_args()

    if args.factor < 1:
        parser.error("--factor must be at least 1")

    target = args.out / f"x{args.factor}" / "data"
    target.mkdir(parents=True, exist_ok=True)

    cycle = build_patient_cycle(args.src / "patients.csv", args.seed)
    if args.factor > len(cycle):
        parser.error("--factor cannot exceed the number of patients")

    print(f"Scaling {args.src} by {args.factor} -> {target}")
    for name in DIMENSION_FILES:
        shutil.copyfile(args.src / name, target / name)
        print(f"  {name:<16} copied unchanged")
    for name, (id_col, enc_col) in FACT_FILES.items():
        rows = scale_fact_file(args.src / name, target / name, args.factor, id_col, enc_col, cycle)
        print(f"  {name:<16} {rows:>12,} rows")
    print("Done. Load with schema.sql + load.sql run from", target.parent)


if __name__ == "__main__":
    main()
