# ADR-001: Scale the extract by copying whole patient histories onto other patients, with a default factor of 4

- **Status:** Accepted
- **Date:** 2026-12-02
- **Decision owner:** Ainoo Ebenezer (Data Engineer)

## Context

The brief requires every timing to be reported at a scaled size, "the script's default factor and again at three times that factor", using `scale_up.py`, which grows the sample CSVs "with the same structure and the same kinds of problems, to a size where a slow design actually shows."

The bundle did not include `scale_up.py`, so the method had to be designed. It matters: if the scaled data were cleaner or dirtier than the sample, every timing and every finding measured on it would describe a different hospital.

Two facts shaped the decision:

- The brief describes production as **about 500,000 encounters, about 40,000 patients and a few hundred providers**. The sample has **138,688 encounters, 40,520 patients and 318 providers**. So patients and providers are already full size; only encounters and their details (diagnoses, procedures, billing) are a sample.
- Profiling found 16 data problems (see `docs/data_findings.md`), several defined by relationships between rows: duplicate visits, duplicate bills, orphan references, overlapping timelines and the 1 July 2025 department cut-over. A scaling method can easily create or destroy these.

- (+) **Assumptions:**

| Assumption | Verified? | How |
|---|---|---|
| Patients and providers are at production size; only visit-level tables are sampled | Partly | Matches the brief's figures (≈40k patients, a few hundred providers); not confirmed with the client |
| Copying histories preserves every problem rate | Yes | Scale fingerprint, sample vs ×4 (see "What this survives") |
| A factor-1 run reproduces the sample exactly | Yes | Byte-for-byte comparison of all 8 files |
| More visits per patient is realistic at production size | Plausible | Brief: ~500k visits over ~40k patients ≈ 12 per patient over two years, vs ≈ 3.4 in the sample |

## Decision

I scale the four visit-level tables by writing them `factor` times. Copy 0 is the original. In each further copy, every real patient's **entire visit history is reassigned to a different existing patient**, while dates and providers are kept, and every copied row gets a new ID (original + copy × 10,000,000) that its diagnoses, procedures and bills follow. Missing-patient IDs are shifted by the same offset so they stay orphans. Patients, providers, departments and specialties are not copied. The default factor is **4** (≈555k encounters); the growth test uses **12** (≈1.66M).

## Alternatives considered

### Alternative A: Naive copy (new IDs, same patient, same dates)

- **How it would work:** Duplicate every visit with a new ID and leave everything else unchanged.
- **Why it is attractive:** The simplest possible script.
- **Why rejected:** Each copy becomes an exact duplicate of a real visit (same patient, provider and date). It would add hundreds of thousands of fake duplicate visits and same-day "readmissions", so the scaled data would not have "the same kinds of problems".

### Alternative B: Synthetic generation from fitted distributions

- **How it would work:** Learn the distributions (visit types, dates, codes, amounts) and generate new rows.
- **Why it is attractive:** Full control over size and shape, no reuse of real rows.
- **Why rejected:** Every one of the 16 data problems would have to be re-created deliberately. Missing or mis-sizing one would make the scaled data cleaner than the original and the timings flattering. Much more work, with a high risk of subtle error.

### Alternative C: Copy histories with a fractional factor of 3.6 (≈500k encounters)

- **How it would work:** As decided, but with a partial last copy to match the brief's "half a million" exactly.
- **Why it is attractive:** Matches the stated production size.
- **Why rejected:** A partial copy would take a non-random subset and break the "exactly the same rate" property. Factor 4 (≈555k) is today's size plus about 11%, close to next year's 20% growth, and the 3× run (≈1.66M) covers growth well beyond that.

### Alternative D: A larger default factor (5)

- **How it would work:** ≈693k encounters by default, ≈2.1M at 3×.
- **Why it is attractive:** More headroom.
- **Why rejected:** It moves the default away from today's realistic size, and slows every load and benchmark on the 2 CPU / 2 GB container without adding evidence that factor 4 and 12 do not already give.

## Consequences

- **What this buys:** Scaled data with every measured problem at exactly the same rate as the sample, reproducible from a fixed seed (42), generated with the Python standard library only (streaming, low memory). It is loaded with the client's `schema.sql` and `load.sql` unchanged: they are run from `data/scaled/x<factor>/`.
- **What this costs:**
  - Patients have more visits, so **readmission-style counts rise faster than the factor** (next visit within 30 days: 7.8× at factor 4; visit after an "expired" discharge: 5.1×). Readmission **rates** measured at scale will differ from the sample's and must be reported as scale results, not as the hospital's true rate.
  - Copies share the same dates, so each day carries `factor` times the visits. Monthly patterns are preserved exactly; daily volume is uniformly scaled.
  - Duplicate patients (F-04) do not grow, because the patients table does not grow.
- **What it costs the client if I am wrong:** If the scaled data did not behave like production, the timings would mislead: a design could look fast here and be slow in production, or the reverse. The fingerprint limits this risk for data problems; it does not prove the *query workload* matches production.
- **What would make me revisit this:** Evidence that patients or providers are themselves sampled (the client's real counts), or a production profile showing a different visit-per-patient pattern.

## What this survives

- (+) **Evidence / tests run:**
  - **Identity test:** `--factor 1` output is byte-identical to the 8 original files.
  - **Scale fingerprint** (`sql/profiling/13_scale_fingerprint.sql`), sample → ×4:

    | Metric | Sample | ×4 | Ratio |
    |---|---|---|---|
    | Encounters / diagnoses / procedures / billing | 138,688 / 255,612 / 126,377 / 136,612 | 554,752 / 1,022,448 / 505,508 / 546,448 | 4× |
    | Patients / providers | 40,520 / 318 | 40,520 / 318 | unchanged |
    | Orphan visits (patient / provider), orphan bills | 95 / 240 / 311 | 380 / 960 / 1,244 | 4× |
    | Duplicate bill copies / duplicate diagnoses | 420 / 2,100 | 1,680 / 8,400 | 4× |
    | Department empty (pre-upgrade) / discharge before admission / open visits | 57,434 / 180 / 565 | 229,736 / 720 / 2,260 | 4× |
    | Duplicate encounters (extra) | 262 | 1,051 | 4.01× (3 genuine chance collisions) |
    | Visit after an "expired" discharge | 1,970 | 10,015 | 5.1× (expected rise) |
    | Next visit within 30 days | 33,463 | 262,418 | 7.8× (expected rise) |

  - **Scale fingerprint, sample → ×12** (the growth test): every exact-multiple metric is exactly 12× (encounters 1,664,256; billing 1,639,344; orphan bills 3,732; duplicate bill copies 5,040; department empty 689,208). Three metrics differ, as expected:

    | Metric | Sample | ×12 | Ratio |
    |---|---|---|---|
    | Duplicate encounters (extra) | 262 | 3,214 | 12.27× (70 chance collisions: copies landing on the same patient, day and provider) |
    | Visit after an "expired" discharge | 1,970 | 31,408 | 15.9× |
    | Next visit within 30 days | 33,463 | 1,275,117 | 38.1× (77% of all visits) |

  - **Limit found at ×12:** about 41 visits per patient over two years, against about 12 implied by the brief for production. Readmission answers at ×12 are therefore artefacts and are not reported. Q3's timing at ×12 is an upper bound, because its work grows with visits per patient, not just with total rows.

- (+) **Challenges it withstands:**
  - **A defect in the first version was caught by this test and fixed.** Orphan patient IDs were originally left unchanged, so every copy of an orphan visit duplicated the original visit: duplicate encounters came out at 1,336 instead of ≈1,048. Orphan patient IDs are now shifted by the copy offset, like orphan bill references.
  - **Self-duplication:** the reassignment is a shuffled cycle where copy *k* moves each history *k* places, so no patient receives their own history and no patient receives the same history twice.
  - **The given files stay untouched:** no edits to `schema.sql`, `load.sql` or the sample CSVs.
