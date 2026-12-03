-- One-off setup, done by the DBA, run in the CLINICAL database as an administrator.
--
-- The only thing the clinical side provides is a read-only login. No table, view,
-- index, function or setting is added to the clinical database.
-- (In this lab the clinical schema is re-created by schema.sql on every reload,
--  which also removes these grants, so re-run this file after reloading the source.)
--
-- Run:  docker compose exec db psql -U healthtech -d healthtech -f /workspace/sql/reporting/00_admin_setup.sql

\set ON_ERROR_STOP on

-- A login that can only read. No password here: inside the container it connects over the
-- local socket. In production the DBA sets a password, stored only in the user mapping.
SELECT 'CREATE ROLE clinical_reader LOGIN'
WHERE  NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'clinical_reader') \gexec

ALTER ROLE clinical_reader SET default_transaction_read_only = on;
GRANT CONNECT ON DATABASE healthtech TO clinical_reader;
GRANT USAGE  ON SCHEMA clinical TO clinical_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA clinical TO clinical_reader;

-- The reporting layer lives in its own database on the same server (ADR-002).
SELECT 'CREATE DATABASE reporting'
WHERE  NOT EXISTS (SELECT FROM pg_database WHERE datname = 'reporting') \gexec
