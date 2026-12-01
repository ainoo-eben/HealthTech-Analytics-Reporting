-- Schema check: what does the clinical database actually enforce?
-- Reads Postgres's own catalog rather than trusting the comments in schema.sql.
-- contype: p = primary key, f = foreign key, u = unique, c = check
-- Result (sample data, 2026-12-01): 8 rows, all 'p'. No FK, UNIQUE or CHECK constraints.

SELECT conrelid::regclass AS table_name,
       conname,
       contype
FROM   pg_constraint
WHERE  connamespace = 'clinical'::regnamespace
ORDER  BY 1;
