### Instructions

HealthTech Analytics provides analytics to a network of hospitals, but its clinical system is a normalized transactional database: great at recording care, unusable for the monthly reports leadership demands. Dr. Efua Mensah, Director of Clinical Informatics, has approved a separate reporting layer and needs someone to design and build it. The work isn't "write four SQL queries." It's deciding what a reporting layer should look like when the source system was never built to answer these questions quickly, and proving the design holds up under a leadership meeting's patience.

### Background

HealthTech's clinical system records patients, providers, encounters, diagnoses, procedures, and billing, built to record care accurately, one transaction at a time, not to answer "how busy was Cardiology in March" quickly.

- Scale: about half a million encounters over two years, forty-odd thousand patients, a few hundred providers.

- Growth: roughly 20% a year; the design must hold at next year's scale.

- Stack: everything runs on PostgreSQL, clinical system and reporting layer alike.

- Team split: some want to add indexes to the clinical database, others to move everything to MongoDB. Efua wants a professional view on both.

### Problem Statement

Every report leadership asks for drags the clinical database to its knees, a patient-care risk, so the DBA blocks analyst access during business hours. Leadership approved a separate reporting layer on condition the clinical database is never touched.

A contractor handed Efua's team a reporting solution built of unreadable stored procedures; she cancelled the contract rather than sign off on it, and this engagement's vendor budget came from that decision reaching the board. A readmission penalty starts biting next fiscal year, and today nobody can compute a readmission rate in under an hour.

Four questions need answers fast enough to pull up mid-meeting:

- How busy is each specialty, month by month? Encounter volumes and distinct patients by visit type (outpatient, inpatient, emergency), per month, instantly.

- What conditions and treatments go together? Common diagnosis-and-procedure combinations network-wide.

- Which specialties keep readmitting patients? Readmission rates by specialty; a readmission means a discharge followed by a new encounter for the same patient within 30 days. Tell her if that definition has holes.

- Where does the money come from? Revenue by specialty by month, from billing.

She also wants it refreshed on a documented schedule, understandable from a diagram and rationale, not a black box one analyst alone runs.

### Resources Given
A clinical extract from production: a PostgreSQL schema and CSV data covering patients, providers, specialties, departments, encounters, diagnoses, procedures, and billing, plus a load script. Efua is told it's "fine," and distrusts that. The data is messy on purpose, with undocumented problems; finding them is graded, not everything that looks wrong is wrong.

The bundle also contains the server: docker-compose.yml starts PostgreSQL 16 on modest hardware with default settings (password in your own .env, from .env.example), and README.md explains how to load the data. The CSVs are a small sample of the extract; scale_up.py grows them, with the same structure and the same kinds of problems, to a size where a slow design actually shows. Report every timing at the scaled size, measured with the program's shared measurement template: the median of several warm runs plus one cold run. Time the four questions at the script's default factor and again at three times that factor, so Efua can see the design still holds at next year's growth and beyond.

### Constraints
- Everything runs on PostgreSQL and stays there: no new products this year. The reporting layer is a separate schema or database on existing infrastructure.

- The clinical database is never touched: it was slowing bedside systems and forced the DBA to block analyst access, so the reporting layer must sit apart from it.

- Provider department history must be tracked from now on, built in from the start (compliance has flagged it): reports about the past must reflect where a provider was at the time, not today; the system currently stores only their current department.

- State plainly, with evidence, how much of that history is recoverable versus lost: "partially recoverable, here's how, here's my confidence level," not a comfortable guess.

### Deliverables
A written diagnosis: Answer all four questions against the clinical schema as-is, with timings, then a findings memo: every problem found, how detected, its impact, ranked by risk.

1. A working reporting layer: An ERD of the source system and your design; DDL on PostgreSQL; load logic with refresh behavior. Re-answer all four questions against your layer, with timings, explained for a smart non-DBA.

2. Decision notes: 3–6 ADRs: what one row of your central table means, how you handled the diagnosis-procedure many-to-many relationship, what you pre-computed, and how you're tracking provider department history, plus a NoSQL memo: which workloads suit a document or key-value store, and why the rest stay relational.

3. A one-page memo to Dr. Mensah: Business language, no jargon: what you built against her success criteria, findings, recommendation, and what you couldn't verify.

4. One improvement beyond the brief: Justified in terms of what it's worth to Efua or her team.

### Rubric
Your work is graded against these weighted criteria.

| Criterion         | Description | Weight |
|-------------------|-------------|--------|
| Analyze           | What's Assessed: Data diagnosis · What "Good" Looks Like: Proves the schema's pain with real timings, surfaces misleading problems, ranked by risk. | 20% |
| Apply / Create    | What's Assessed: Reporting layer · What "Good" Looks Like: Defended against alternatives, answers all four questions inside the latency budget with measurement shown at the default scale and at 3× it; source untouched; refreshes work. | 20% |
| Evaluate          | What's Assessed: Reasoning · What "Good" Looks Like: Every judgement call named and defended, including an honest provider-history recoverability answer and a NoSQL memo. | 20% |
| Evaluate / Create | What's Assessed: Client memo · What "Good" Looks Like: Actionable without a follow-up meeting, in Dr. Mensah's language, with the caveats she needs. | 20% |
| Evaluate / Create | What's Assessed: Improvement beyond the brief · What "Good" Looks Like: Solves a real problem for Efua or her team, actually built, worth stated in her terms. | 20% |
