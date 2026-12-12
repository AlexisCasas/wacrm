-- COMMITTED synthetic fixture for the FIN-08 runner end-to-end test (scripts/qa/fin08/run-runner-e2e.sh). Run it LAST in the job: the rows stay in the CI database.
-- Orders: a delivered 40/100 (balance 60), b delivered 0/50 (50), c paid, d not delivered (held), e delivered 20/70 (50), h payment under review (held).
\set ON_ERROR_STOP on
BEGIN;
\i supabase/ci/fin08-fixtures.sql
SELECT 'FIXTURE|' || pg_temp.uid('acc') || '|' || pg_temp.uid('sup');
COMMIT;
