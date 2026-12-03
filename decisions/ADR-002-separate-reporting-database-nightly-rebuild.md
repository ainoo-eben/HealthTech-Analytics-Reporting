# ADR-002: Put the reporting layer in its own database on the same server, filled by one read-only snapshot per night and rebuilt in a single transaction

- **Status:** Accepted
- **Date:** 2026-12-03
- **Decision owner:** Ainoo Ebenezer (Data Engineer)

## Context

Reports run against the clinical database slow down bedside systems, so the DBA blocks analyst access during business hours. Leadership approved a reporting layer "on condition the clinical database is never touched". The brief allows "a separate schema or database on existing infrastructure" on PostgreSQL, with no new products this year. It also asks for a documented refresh schedule and a layer that is not "a black box one analyst alone runs".

Any reporting layer must read the source at some point, or it has no data. So "never touched" is read here as three promises: **nothing is created or changed in the clinical database; reports never run against it; and the layer reads it only at refresh time, read-only, outside business hours.**

- (+) **Assumptions:**

| Assumption | Verified? | How |
|---|---|---|
| The only spare capacity is the existing PostgreSQL server | Partly | Brief: "existing infrastructure", "no new products this year". Not confirmed with the DBA |
| Leadership reports can be as of last night (monthly questions) | No | Inferred from the four questions, all monthly or longer. To confirm with Dr. Mensah |
| The source has no reliable "last changed" column | Yes | `schema.sql`: no updated_at or created_at on any table; deletions are invisible |
| Granting a read-only login does not count as "touching" the clinical database | Partly | It changes permissions, not data or structure. Any reporting option needs it. The DBA performs it |

## Decision

I put the reporting layer in **a separate database (`reporting`) on the same PostgreSQL server**. Each night it reads the clinical tables **once**, through PostgreSQL's built-in foreign-data link (`postgres_fdw`), using a **read-only login**, into a staging copy. It then **rebuilds every reporting table from that copy inside one transaction**: either everything is replaced or nothing is. Provider history (ADR-006) and the refresh log are the only tables kept between runs. The refresh is scheduled for **02:00 daily** (`docs/reporting_layer.md`).

## Alternatives considered

### Alternative A: A separate schema in the clinical database

- **How it would work:** Reporting tables in a `reporting` schema next to `clinical`, filled with `INSERT … SELECT` within the same database.
- **Why it is attractive:** Simplest to build, and the fastest copy: 8.0 s for the two largest tables at 3× scale, against 11.1 s through the link.
- **Why rejected:** Analysts would have to connect to the clinical database to read their reports, which reopens the access the DBA closed. The client's own reload script runs `DROP SCHEMA clinical CASCADE`, and the test showed this **silently deletes any reporting object that depends on clinical tables** (a view did not survive; a copied table did). Objects would also sit inside the database leadership said must not be touched.

### Alternative B: A separate server (physical replica or logical replication)

- **How it would work:** Stream the clinical data to a second server and build the layer there.
- **Why it is attractive:** The only option that also separates CPU, memory and disk from the clinical system.
- **Why rejected:** It needs a server we cannot assume exists ("existing infrastructure"). A physical replica is read-only, so no reporting tables could be built on it. Logical replication needs a configuration change and a restart **on the clinical server** (`wal_level = logical`), which is touching it. It stays the recommended next step if a server becomes available, and this design makes that move cheap: only the link's host name changes.

### Alternative C: Views over the clinical tables (no stored copy)

- **How it would work:** The layer is a set of views; every report runs live against the source.
- **Why it is attractive:** Always current, nothing to refresh.
- **Why rejected:** It is today's problem with a new name. Every report would still read whole clinical tables, as the baseline measured (up to 10.5 s and about 300 MB of temporary files per run at 3×).

### Alternative D: Incremental refresh (load only what changed since last night)

- **How it would work:** Track a "high-water mark" and copy only new or changed rows.
- **Why it is attractive:** Less data moved each night as the database grows.
- **Why rejected:** The source has no "last changed" column, and deletions leave no trace, so an incremental load could not be trusted to stay correct. A full rebuild takes **37 s at today's size and about 2 minutes at 3×**, well inside a nightly window. It is simpler to verify: every run reconciles to the source from scratch.

## Consequences

- **What this buys:**
  - Analysts connect only to `reporting`, so the DBA's block on the clinical database can stay exactly as it is.
  - The clinical database gets one sequential read per table per night, inside one consistent snapshot, and nothing else.
  - A failed or interrupted refresh leaves the previous night's data intact.
  - Moving to a separate server later means changing one connection setting.
- **What this costs:**
  - Data is up to one day old.
  - Both databases still share the server's CPU and memory, during the 37 s to 2 minute refresh only.
  - Each refresh copies the full source (about 300 MB today, about 900 MB at 3×), and the link adds about 40% to the copy time.
- **What it costs the client if I am wrong:** If reports must be same-day, a nightly refresh is too slow. The refresh can run more often (it takes under a minute today), but each run reads the clinical tables once, so it should stay outside business hours. If the server itself is the bottleneck, only Alternative B fixes that.
- **What would make me revisit this:** A spare server becoming available, a need for same-day data, or a refresh time approaching the nightly window (about 10 minutes would still leave large headroom).

## What this survives

- (+) **Evidence / tests run:**
  - Placement experiment (`sql/experiments/placement_tests.sql`, at 3× scale): copy within one database 1.65 s + 6.35 s; through the link 4.02 s + 7.09 s (1.4×). `DROP SCHEMA … CASCADE` removed the dependent view and kept the copied table.
  - Refresh time: sample 13.5 s; 4× median 36.8 s (11 runs, 31.7–40.8 s); 12× 113.5–117.9 s (3 runs). Linear in data size.
  - Reliability tests (`scripts/test_reporting.py`, `results/tests/reporting_tests_x4.txt`), all passed:
    - two refreshes give identical results;
    - killing a refresh half-way leaves the previous data unchanged, and the next run succeeds;
    - a refresh changes nothing in the clinical database (objects, row counts and write counters identical), and a write through the link is refused: "cannot execute INSERT in a read-only transaction".
- (+) **Challenges it withstands:**
  - **The client's reload script:** nothing in `reporting` depends on the clinical schema's objects. Only the read grant needs re-applying after a reload.
  - **3× growth:** refresh time scales linearly, and report queries do not grow at all (ADR-005).
  - **A bad or partial source:** blocking data-quality checks roll the refresh back. Loading the sample after 12× data was refused, because encounters fell by 91.7%.
