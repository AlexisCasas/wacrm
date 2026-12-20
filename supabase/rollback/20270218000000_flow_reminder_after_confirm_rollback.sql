-- Refuses while an account has the option on or an active run is bound to an order (the association would be lost).
BEGIN;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.account_flow_followup_settings WHERE reminder_after_confirm)
     OR EXISTS (SELECT 1 FROM public.flow_runs WHERE order_id IS NOT NULL AND status = 'active') THEN
    RAISE EXCEPTION 'refused: switch reminder_after_confirm off and let or stop the bound reminders first';
  END IF;
END $$;
DROP TRIGGER IF EXISTS flow_runs_reminder_bind ON public.flow_runs;
DROP TRIGGER IF EXISTS order_financials_stop_reminder ON public.order_financials;
DROP TRIGGER IF EXISTS order_cancellations_stop_reminder ON public.order_cancellations;
CREATE OR REPLACE FUNCTION public.stop_contact_automations_for_order(p_account UUID, p_contact UUID, p_actor UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_now TIMESTAMPTZ := clock_timestamp();
BEGIN
  IF p_contact IS NULL THEN RETURN FALSE; END IF;
  -- Same row lock the Automation schedulers take, so "schedule a wait" and "stop" are serialized.
  PERFORM 1 FROM contacts WHERE id = p_contact AND account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN RETURN FALSE; END IF;

  INSERT INTO contact_automation_settings (contact_id, account_id, keyword_automations_paused, order_stop_at, updated_at, updated_by_user_id)
  VALUES (p_contact, p_account, TRUE, v_now, v_now, p_actor)
  ON CONFLICT (contact_id) DO UPDATE
    SET keyword_automations_paused = TRUE, order_stop_at = EXCLUDED.order_stop_at,
        updated_at = EXCLUDED.updated_at, updated_by_user_id = EXCLUDED.updated_by_user_id;

  -- Flows: an active run (including one parked at a durable wait) can neither be claimed nor resumed once it is not 'active'.
  UPDATE flow_runs SET status = 'paused_by_agent', ended_at = v_now, end_reason = 'order_confirmed'
   WHERE account_id = p_account AND contact_id = p_contact AND status = 'active';

  -- Automations: waits and retries queued earlier are cancelled for good (never revived by "Reanudar").
  UPDATE automation_pending_executions SET status = 'done'
   WHERE account_id = p_account AND contact_id = p_contact AND status IN ('pending', 'running');

  RETURN TRUE;
END;
$$;
CREATE OR REPLACE FUNCTION public.flow_run_stopped_by_order(p_account UUID, p_contact UUID, p_run UUID)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1
      FROM contact_automation_settings s
     WHERE s.contact_id = p_contact AND s.account_id = p_account AND s.order_stop_at IS NOT NULL
       AND ((s.keyword_automations_paused AND s.updated_at = s.order_stop_at)
            OR EXISTS (SELECT 1 FROM flow_runs r WHERE r.id = p_run AND r.account_id = p_account AND r.started_at <= s.order_stop_at))
  );
$$;
DROP FUNCTION IF EXISTS public.flow_reminder_may_continue(uuid, uuid);
DROP FUNCTION IF EXISTS public.flow_reminder_sole_open_order(uuid, uuid);
DROP FUNCTION IF EXISTS public.flow_reminder_order_open(uuid, uuid);
DROP FUNCTION IF EXISTS public.flow_reminder_enabled(uuid);
DROP FUNCTION IF EXISTS public.flow_reminder_bind();
DROP FUNCTION IF EXISTS public.flow_reminder_order_closed();
DROP INDEX IF EXISTS public.idx_flow_runs_order;
ALTER TABLE public.flow_runs DROP COLUMN IF EXISTS order_id, DROP COLUMN IF EXISTS ended_by_user_id;
ALTER TABLE public.account_flow_followup_settings DROP COLUMN IF EXISTS reminder_after_confirm;
COMMIT;
