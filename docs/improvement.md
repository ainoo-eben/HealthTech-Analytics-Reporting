# Improvement beyond the brief: a data-quality gate that stops bad data reaching leadership

## The problem it solves

Dr. Mensah was told the extract was "fine" and did not believe it. She was right: profiling found 16 problems. The brief asks for a one-off diagnosis, but **the source keeps producing data every day**, and nothing in it enforces any rule (F-01). So tomorrow's extract can be worse than today's in ways nobody notices until a wrong number reaches a leadership meeting, or a readmission penalty calculation:
- a partial extract;
- a front-end release that stops recording departments;
- a new code format;
- a jump in duplicate bills.

A reporting layer that refreshes nightly without checking its input would turn one bad night into a wrong report the next morning, with no warning and no record.

## What I built

Built into the nightly refresh (`sql/reporting/01_schema.sql`, `02_refresh.sql`, `scripts/refresh.py`):

1. **17 checks run on every refresh**, each tied to a finding and stored as configuration (`ops.dq_check`), not hidden in code:
   - **9 blocking checks.** Every source row is accounted for (encounters, bills, charges); summaries equal the detail; provider history has no overlaps and exactly one current row per provider; the source has not lost more than 5% of its encounters since the last good refresh; visits since the upgrade still carry their department.
   - **8 warning checks**, with limits set from the measured baseline. For example: duplicate bills 0.31% (warn above 1%); orphan bills 0.23% (warn above 1%); undotted diagnosis codes 5.9% (warn above 12%).
2. **A gate.** If any blocking check fails, the whole refresh is rolled back. Reports keep showing the last good data, and the refresh exits with the failed check's name and value so the scheduler can alert.
3. **A history.** Every result of every check is kept in `ops.dq_result`, with a ready-made view of the latest run (`ops.dq_latest`). The team can show IT a trend ("duplicate bills went from 0.3% to 2% after the March release") instead of an anecdote.
4. **A run log.** `ops.refresh_log` records every attempt (success, failed with reason, or abandoned) with row counts, and only one refresh can run at a time.

## What it is worth to Dr. Mensah

- **Leadership never sees numbers built on a broken load.** The worst case becomes "this morning's report is one day old, and we know why", not "this morning's report is wrong and nobody knows".
- **It already caught a real case.** When the sample extract was loaded after the 3× test data, the source appeared to lose 91.7% of its encounters. The gate refused the refresh and kept the previous data (`results/tests/gate_sample_after_x12.txt`). In production, that is exactly what a truncated extract looks like.
- **Proof that the numbers reconcile, every night.** Every encounter, bill and dollar in the source is accounted for in the reports or in a quarantine table with a reason. That is the answer to "is it fine?" that she can give the board.
- **Not a black box.** The checks are readable rows in a table, linked to the findings document, with thresholds the team can change without touching code. This is the opposite of the stored procedures she refused to sign off.
- **It protects the readmission number** ahead of the penalty year. Duplicate visits create fake readmissions, and missing departments break specialty attribution. Both are watched every night.

## What it cost

- **Run time:** about 1 second per refresh at today's size, about 3% of the 37-second refresh.
- **Build effort:** roughly 130 lines of SQL and 40 lines of Python, within the existing refresh. No new product.
- **Ongoing:** thresholds may need adjusting as the data improves (for example, once the source fixes the code formats). Adjusting one is a one-line update, documented in the runbook (`docs/reporting_layer.md`, section 4).
- **Tested:** a source copy with 10% of encounters deleted was refused, and the previous data was unchanged (`scripts/test_reporting.py`, test 5: passed).
