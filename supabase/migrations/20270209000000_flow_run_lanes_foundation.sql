-- ============================================================
-- FLOW-LANES-01: schema foundation for product follow-ups that run next to other flows. NO behaviour change.
--
--  * flow_runs.lane ('main' | 'follow_up' | 'follow_up_pending'), default 'main'. No code writes it yet.
--  * account_flow_followup_settings: per account, absent row = 'off'. 'on' allows non-main runs; 'draining' lets existing ones
--    finish or be promoted but refuses new ones. It cannot go to 'off' while active non-main runs exist.
--  * uq_flow_runs_active_lane: one active run per (account, contact, lane).
--  * idx_one_active_run_per_contact is deliberately KEPT, so every account still has at most ONE active run. Dropping it is a
--    later, separate migration, only after the engine understands lanes (see docs/flows/followup-lanes-design.md).
--
-- ROLLBACK: supabase/release/flow-lanes-01-rollback.sql
-- ============================================================
SET lock_timeout = '5s';

ALTER TABLE public.flow_runs ADD COLUMN IF NOT EXISTS lane text NOT NULL DEFAULT 'main';
ALTER TABLE public.flow_runs DROP CONSTRAINT IF EXISTS flow_runs_lane_check;
ALTER TABLE public.flow_runs ADD CONSTRAINT flow_runs_lane_check CHECK (lane IN ('main', 'follow_up', 'follow_up_pending'));

CREATE TABLE IF NOT EXISTS public.account_flow_followup_settings (
  account_id uuid PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  mode text NOT NULL DEFAULT 'off' CHECK (mode IN ('off', 'on', 'draining')),
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.account_flow_followup_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.account_flow_followup_settings FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.account_flow_followup_settings TO service_role;

-- A non-main run may only be CREATED, MOVED to another lane or account, or REACTIVATED while its account allows it. Closing or
-- touching a run that is already in place is always possible. FOR SHARE serialises against a concurrent mode change or delete.
CREATE OR REPLACE FUNCTION public.flow_run_lane_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_mode text;
BEGIN
  IF NEW.lane = 'main' THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.lane = OLD.lane AND NEW.account_id = OLD.account_id AND (NEW.status <> 'active' OR OLD.status = 'active') THEN
      RETURN NEW;
    END IF;
  END IF;
  SELECT s.mode INTO v_mode FROM account_flow_followup_settings s WHERE s.account_id = NEW.account_id FOR SHARE;
  IF v_mode = 'on' THEN RETURN NEW; END IF;
  IF v_mode = 'draining' AND TG_OP = 'UPDATE' THEN
    -- only a live non-main run may change lane (promotion); nothing is created or brought back
    IF OLD.lane <> 'main' AND OLD.status = 'active' AND OLD.account_id = NEW.account_id THEN RETURN NEW; END IF;
  END IF;
  RAISE EXCEPTION 'flow_lane_not_enabled' USING ERRCODE = 'check_violation';
END $$;

DROP TRIGGER IF EXISTS flow_runs_lane_guard ON public.flow_runs;
CREATE TRIGGER flow_runs_lane_guard BEFORE INSERT OR UPDATE OF lane, account_id, status ON public.flow_runs
  FOR EACH ROW EXECUTE FUNCTION public.flow_run_lane_guard();

-- The switch cannot be turned off, deleted or truncated while active non-main runs exist. The check must see what concurrent
-- transactions committed while this one waited for the row lock, hence READ COMMITTED only.
CREATE OR REPLACE FUNCTION public.flow_followup_mode_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    IF EXISTS (SELECT 1 FROM flow_runs r WHERE r.status = 'active' AND r.lane <> 'main') THEN
      RAISE EXCEPTION 'flow_followup_runs_still_active' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NULL;
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.account_id <> OLD.account_id THEN RAISE EXCEPTION 'flow_followup_account_is_immutable' USING ERRCODE = 'check_violation'; END IF;
    NEW.updated_at := now();
    IF NEW.mode <> 'off' THEN RETURN NEW; END IF;
  ELSIF NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = OLD.account_id) THEN
    RETURN OLD; -- cascade of an account deletion: its runs go with it
  END IF;
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'flow_followup_needs_read_committed' USING ERRCODE = 'check_violation';
  END IF;
  IF EXISTS (SELECT 1 FROM flow_runs r WHERE r.account_id = OLD.account_id AND r.status = 'active' AND r.lane <> 'main') THEN
    RAISE EXCEPTION 'flow_followup_runs_still_active' USING ERRCODE = 'check_violation';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;

DROP TRIGGER IF EXISTS account_flow_followup_mode_guard ON public.account_flow_followup_settings;
CREATE TRIGGER account_flow_followup_mode_guard BEFORE UPDATE OR DELETE ON public.account_flow_followup_settings
  FOR EACH ROW EXECUTE FUNCTION public.flow_followup_mode_guard();
DROP TRIGGER IF EXISTS account_flow_followup_truncate_guard ON public.account_flow_followup_settings;
CREATE TRIGGER account_flow_followup_truncate_guard BEFORE TRUNCATE ON public.account_flow_followup_settings
  FOR EACH STATEMENT EXECUTE FUNCTION public.flow_followup_mode_guard();

REVOKE ALL ON FUNCTION public.flow_run_lane_guard(), public.flow_followup_mode_guard() FROM PUBLIC, anon, authenticated;

CREATE UNIQUE INDEX IF NOT EXISTS uq_flow_runs_active_lane ON public.flow_runs (account_id, contact_id, lane) WHERE status = 'active';

RESET lock_timeout;
