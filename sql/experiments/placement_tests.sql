-- Placement tests: where should the reporting layer live?
-- Evidence for the placement ADR. Compares:
--   A. a separate schema in the same database (copy with INSERT ... SELECT)
--   B. a separate database on the same server (copy through postgres_fdw)
-- Run against whatever scale is loaded (x12 at the time of writing).
-- Creates only trial objects and removes them at the end. The clinical schema is read, never changed.
--
-- Run:  docker compose exec db psql -U healthtech -d healthtech -f /workspace/sql/experiments/placement_tests.sql

\set ON_ERROR_STOP on
\timing on

\echo
\echo '== Test 1a: option A, copy inside the same database'
DROP SCHEMA IF EXISTS trial_same_db CASCADE;
CREATE SCHEMA trial_same_db;
CREATE TABLE trial_same_db.encounters AS SELECT * FROM clinical.encounters;
CREATE TABLE trial_same_db.diagnoses  AS SELECT * FROM clinical.diagnoses;

\echo
\echo '== Test 2: does DROP SCHEMA ... CASCADE (as in schema.sql) remove our dependent objects?'
DROP SCHEMA IF EXISTS trial_src CASCADE;
CREATE SCHEMA trial_src;
CREATE TABLE trial_src.t (id int);
CREATE VIEW  trial_same_db.depends_on_source AS SELECT * FROM trial_src.t;
CREATE TABLE trial_same_db.copied_from_source AS SELECT * FROM trial_src.t;
DROP SCHEMA trial_src CASCADE;
SELECT 'view (depends on source)'  AS object, to_regclass('trial_same_db.depends_on_source')  IS NOT NULL AS survived
UNION ALL
SELECT 'table (copied from source)',          to_regclass('trial_same_db.copied_from_source') IS NOT NULL;
DROP SCHEMA trial_same_db CASCADE;

\echo
\echo '== Test 1b: option B, copy from a separate database through postgres_fdw'
DROP DATABASE IF EXISTS reporting_trial;
CREATE DATABASE reporting_trial;
\c reporting_trial
\timing on
CREATE EXTENSION postgres_fdw;
-- No host = local socket; no password stored in this file.
CREATE SERVER clinical_src FOREIGN DATA WRAPPER postgres_fdw OPTIONS (dbname 'healthtech');
CREATE USER MAPPING FOR CURRENT_USER SERVER clinical_src OPTIONS (user 'healthtech');
CREATE SCHEMA src;
IMPORT FOREIGN SCHEMA clinical LIMIT TO (encounters, diagnoses) FROM SERVER clinical_src INTO src;
CREATE TABLE encounters AS SELECT * FROM src.encounters;
CREATE TABLE diagnoses  AS SELECT * FROM src.diagnoses;
SELECT (SELECT count(*) FROM encounters) AS encounters_copied,
       (SELECT count(*) FROM diagnoses)  AS diagnoses_copied;

\echo
\echo '== Clean up'
\c healthtech
DROP DATABASE reporting_trial;
