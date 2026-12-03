# Memo to Efua

**From:** Ainoo Ebenezer, Data Engineer
**Date:** 3 December 2026
**Subject:** Your reporting layer: what I found, what I built, and two decisions I need from you

## What I found

The clinical data loads without a single error, but it is not "fine". The system checks almost nothing, and that shows in four places that matter to leadership:

- **The readmission rate depends more on its definition than on any data error.** Using the wording leadership gave me (any visit within 30 days of any discharge), **about 25%** of discharges count as readmissions. Counting only unplanned hospital readmissions, and leaving out deaths and transfers, gives **about 7%**. Oncology looks worst under the first definition (22% for hospital stays) only because planned chemotherapy returns are counted. Without them it is average (7%).
- **The "patient died" mark cannot be trusted.** 73% of patients marked as having died have a later visit.
- **Reports about the past put some visits under the wrong specialty.** The system labels every past visit with the doctor's specialty *today*. I now assign each visit to where the doctor actually worked at the time. That moves about 4% of visits.
- **Revenue is overstated by duplicate bills** (0.3%, now removed). More importantly, "charged" and "paid" differ by 31%, so we need one agreed meaning of revenue.

## What I built

A separate reporting database that copies the clinical data once a night and prepares the answers in advance.

| What you asked for | Status | Evidence |
|---|---|---|
| Specialty volumes, instantly | Done: 0.004 seconds (was 1.8, or 2.9 at next year's size and beyond) | Measurement report |
| Conditions and treatments that go together | Done: 0.003 seconds (was 3.3, or 10.5 at 3× size). Duplicate codes merged | Measurement report |
| Readmission rates, and holes in the definition | Done: four definitions side by side, in 0.005 seconds | Readmission answer, findings F-02 |
| Revenue by specialty | Done: charged, paid, and charged minus write-offs, in 0.005 seconds | Measurement report |
| Clinical database never touched | Done: read once a night with read-only access. Tested: nothing in it changed | Test results |
| Provider history from now on | Done: every department change is recorded with its date | Decision note 6, tested |
| How much past history is recoverable | Since July 2025: fully (59% of visits). Before: estimated (41%), with a confidence label on each visit. About 2,600 visits may be wrong and cannot be fixed from this data | Findings F-06 |
| Documented schedule, diagram, not a black box | Done: nightly at 2 a.m., 37 seconds (2 minutes at 3× size). Diagrams, six decision notes, runbook, automated tests | Docs folder |
| **Extra:** a nightly safety check | 17 checks. A bad night's data is refused and yesterday's reports stay | Improvement note |

## What I recommend

1. **Adopt one readmission definition before the penalty year:** unplanned hospital readmissions within 30 days, excluding deaths and transfers, with duplicate patient records linked. Confirm it with your clinical leads, and have the death and transfer marks reviewed.
2. **Agree the meaning of revenue with finance.** I suggest money received, with charges shown alongside.
3. **Do neither of the team's two proposals.** Changes inside the clinical database would slow bedside systems and would not speed these reports. A new kind of database would weaken the rules the data most needs. The memo on this is attached.
4. **Ask the clinical system's owners** about four things: visits pointing to missing patients or doctors, the unreliable death mark, emergency visits lasting several days, and the codes "1" and "2" for sex.
5. **If a spare server becomes available,** move the reporting database onto it. That is a one-setting change.

## What I could not stand behind

- Which specialty a doctor worked in **before July 2025**, for doctors who moved. These are estimates, and they are labelled as such.
- **Readmission figures that rely on the death or transfer marks** until they are reviewed.
- **The one-second target** is my reading of "instantly". All timings come from test hardware using copied data at today's size and three times it, not from your servers.
- **Revenue totals.** I worked on a sample extract, so I give proportions, not network totals.
