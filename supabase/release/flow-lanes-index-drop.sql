-- FUTURE STEP, NOT A MIGRATION: retires the global "one active run per contact" index so lane accounts can hold a follow-up next
-- to a main run. Run by hand, only when the lane code (all of its migrations) is deployed. Accounts without lanes keep the same
-- guarantee through uq_flow_runs_active_lane, because all their runs are lane 'main'. Restore: flow-lanes-index-restore.sql.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '5s';
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                 WHERE c.relname = 'uq_flow_runs_active_lane' AND i.indrelid = 'public.flow_runs'::regclass AND i.indisunique AND i.indisvalid) THEN
    RAISE EXCEPTION 'refused: uq_flow_runs_active_lane is missing';
  END IF;
  IF to_regclass('public.flow_inbound_queue') IS NULL OR to_regclass('public.flow_contact_turns') IS NULL OR to_regclass('public.flow_followup_roles') IS NULL
     OR to_regprocedure('public.flow_pause_for_seller(uuid,uuid)') IS NULL
     OR to_regprocedure('public.flow_run_drain_guard()') IS NULL THEN
    RAISE EXCEPTION 'refused: the lane migrations are not all applied';
  END IF;
END $$;
DROP INDEX IF EXISTS public.idx_one_active_run_per_contact;
COMMIT;
