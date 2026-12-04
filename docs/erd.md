# Entity-relationship diagrams

Two diagrams: the clinical source as it is, and the reporting layer built from it. Both render on GitHub (Mermaid). The same diagrams are in `docs/erd.drawio` (one page each, editable in draw.io) and exported as images: [erd-source.png](erd-source.png) and [erd-reporting.png](erd-reporting.png).

## 1. Source: the clinical schema (as delivered)

The database declares **only primary keys**: no foreign key, unique rule or check (F-01). Every line below is a relationship **implied** by column names and confirmed in the data. None is enforced, and each has orphans or anomalies (counts are from the sample).

```mermaid
    erDiagram
    SPECIALTIES ||--o{ PROVIDERS : "specialty_id (implied)"
    DEPARTMENTS ||--o{ PROVIDERS : "department_id = CURRENT only (implied)"
    PATIENTS    ||--o{ ENCOUNTERS : "patient_id (implied, 95 orphans)"
    PROVIDERS   ||--o{ ENCOUNTERS : "provider_id (implied, 240 orphans)"
    DEPARTMENTS |o--o{ ENCOUNTERS : "department_id (implied, empty before 2025-07-01)"
    SPECIALTIES ||--o{ ENCOUNTERS : "specialty_id (implied, copy of the provider CURRENT specialty)"
    ENCOUNTERS  ||--o{ DIAGNOSES : "encounter_id (implied)"
    ENCOUNTERS  ||--o{ PROCEDURES : "encounter_id (implied)"
    PROVIDERS   |o--o{ PROCEDURES : "provider_id (implied)"
    ENCOUNTERS  |o--o{ BILLING : "encounter_id (implied, 311 orphan bills)"

    SPECIALTIES {
        int specialty_id PK
        text specialty_name
    }
    DEPARTMENTS {
        int department_id PK
        text department_name
        int hospital_id "no hospitals table"
        text hospital_name "repeated per row"
    }
    PROVIDERS {
        int provider_id PK
        text full_name
        int specialty_id
        int department_id "current only, no history"
        text npi
        boolean active
        date hired_at
    }
    PATIENTS {
        int patient_id PK
        text first_name
        text last_name
        date date_of_birth
        text sex "10 codings"
        text city
        text region
        date registered_at
    }
    ENCOUNTERS {
        int encounter_id PK
        int patient_id
        int provider_id
        int department_id "from 2025-07-01"
        text visit_type
        date admission_date
        date discharge_date
        text admission_source
        text discharge_disposition
        int specialty_id "denormalised"
    }
    DIAGNOSES {
        int diagnosis_id PK
        int encounter_id
        text icd10_code "two formats"
        text icd10_description
        boolean is_primary
        date diagnosed_at
    }
    PROCEDURES {
        int procedure_id PK
        int encounter_id
        text cpt_code
        text cpt_description
        date performed_at
        int provider_id
    }
    BILLING {
        int billing_id PK
        int encounter_id
        numeric charge_amount
        text payer_type
        date billed_at
        numeric paid_amount
        text payment_status
    }
```

**Read as sentences** (cardinality checked with queries in `sql/profiling/02_implied_relationships.sql`):

- One patient has zero or more encounters. Each encounter should have exactly one patient, but 95 point to none.
- One encounter has zero or more diagnoses and zero or more procedures. There is **no link between a diagnosis and a procedure**: both only point to the encounter (a many-to-many through the encounter).
- One encounter has zero, one or (420 times) two identical bills. 311 bills have no encounter.
- A provider has **one current department**. Earlier departments were overwritten.

## 2. Reporting layer: star schema (database `reporting`, schema `rpt`)

```mermaid
    erDiagram
    DIM_DATE        ||--o{ FACT_ENCOUNTER : "admission_date"
    DIM_PATIENT     ||--o{ FACT_ENCOUNTER : "patient_key (-1 = unknown)"
    DIM_PROVIDER    ||--o{ FACT_ENCOUNTER : "provider_key = version valid on admission date"
    DIM_DEPARTMENT  ||--o{ FACT_ENCOUNTER : "department_key = department AT THE TIME"
    DIM_SPECIALTY   ||--o{ FACT_ENCOUNTER : "specialty_key = specialty AT THE TIME"
    DIM_SPECIALTY   ||--o{ DIM_DEPARTMENT : "department type"
    DIM_DEPARTMENT  ||--o{ DIM_PROVIDER : "department in that period"
    FACT_ENCOUNTER  ||--o{ BRIDGE_ENCOUNTER_DIAGNOSIS : "encounter_id"
    DIM_DIAGNOSIS   ||--o{ BRIDGE_ENCOUNTER_DIAGNOSIS : "normalised ICD-10"
    FACT_ENCOUNTER  ||--o{ BRIDGE_ENCOUNTER_PROCEDURE : "encounter_id"
    DIM_PROCEDURE   ||--o{ BRIDGE_ENCOUNTER_PROCEDURE : "CPT"
    FACT_ENCOUNTER  |o--o{ FACT_BILLING : "attributed_encounter_id (NULL = unattributed)"
    DIM_SPECIALTY   ||--o{ FACT_BILLING : "specialty_key (-1 = unattributed)"

    FACT_ENCOUNTER {
        int encounter_id PK "one row per REAL encounter"
        int patient_key FK
        int person_key "matched duplicate registrations"
        bigint provider_key FK
        int department_key FK
        text department_source "recorded, estimated or unknown"
        int specialty_key FK
        int recorded_specialty_key FK "value stored by the front end"
        text visit_type
        date admission_date FK
        date discharge_date
        text_array dq_flags
        boolean readmitted_x "flags per readmission definition"
    }
    DIM_PROVIDER {
        bigint provider_key PK "SCD type 2"
        int provider_id
        int department_key FK
        int specialty_key FK
        date valid_from
        date valid_to
        boolean is_current
        text change_source
        text confidence
    }
    DIM_PATIENT {
        int patient_key PK
        int person_key
        text sex "normalised"
        int birth_year "no names, no exact birth date"
    }
    DIM_DEPARTMENT {
        int department_key PK
        text department_name
        text hospital_name
        int specialty_key FK
    }
    DIM_SPECIALTY {
        int specialty_key PK
        text specialty_name
    }
    DIM_DIAGNOSIS {
        text diagnosis_key PK "e.g. R07.9"
        text icd10_description
    }
    DIM_PROCEDURE {
        text procedure_key PK
        text cpt_description
    }
    DIM_DATE {
        date date_key PK
        date month_start
        int year
        int quarter
    }
    BRIDGE_ENCOUNTER_DIAGNOSIS {
        int encounter_id PK
        text diagnosis_key PK
        boolean is_primary
        int source_rows
    }
    BRIDGE_ENCOUNTER_PROCEDURE {
        int encounter_id PK
        text procedure_key PK
        int source_rows
    }
    FACT_BILLING {
        int billing_id PK "one row per bill"
        int attributed_encounter_id FK
        int specialty_key FK
        date billed_month
        numeric charge_amount
        numeric paid_amount
        text payment_status
    }
```

**Pre-computed summaries** (one per question, rebuilt every refresh from the tables above):

| Summary | Grain (primary key) | Built from | Answers |
|---|---|---|---|
| `agg_visits_month` | specialty × month × visit type | `fact_encounter` | Q1 |
| `agg_diagnosis_procedure` | diagnosis × procedure | the two bridges | Q2 |
| `agg_readmission_month` | specialty × discharge month × definition | readmission flags on `fact_encounter` | Q3 |
| `agg_revenue_month` | specialty × month | `fact_billing` | Q4 |

**Around the star** (not drawn):
- `quarantine_encounter` and `quarantine_billing` hold the duplicates removed from the facts, each with the ID of the row that was kept.
- `staging.*` is the nightly snapshot of the source.
- `ops.refresh_log`, `ops.dq_check` and `ops.dq_result` record every refresh and data-quality check.

**How each question traces through the model:**

- **Q1:** `fact_encounter` → specialty at the time + admission month + visit type → `agg_visits_month`.
- **Q2:** `fact_encounter` → both bridges, joined on encounter → `agg_diagnosis_procedure`.
- **Q3:** `fact_encounter` (index discharge flags, readmission flags) → specialty of the discharging visit → `agg_readmission_month`.
- **Q4:** `fact_billing` → specialty of the visit at the time (or Unattributed) + billing month → `agg_revenue_month`.
