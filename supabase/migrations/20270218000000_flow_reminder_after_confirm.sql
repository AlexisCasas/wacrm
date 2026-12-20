-- FLOW-REMINDER-02: for an account that opts in, a confirmed order with a balance keeps its ONE payment reminder alive.
--   * Every other run of the contact still stops at the confirmation (commercial follow-up, flows, keyword automations: unchanged).
--   * The reminder belongs to ONE order (flow_runs.order_id). It is bound only when exactly one order of the contact is open
--     (confirmed, not cancelled, not fully paid); with several candidates it stays unbound and the confirmation stops it, as today.
--   * "Fully paid" is order_financials.financial_status = 'paid' (CONFIRMED payments summed against the order price). A voucher that
--     was only recorded, rejected or voided never counts. Paying in full, cancelling the order or the seller's button stop the reminder.
--   * A paid-up or cancelled order is stopped by trigger (never reactivated by a later void/correction: that needs a new reminder).
--   * The send fence (flow_run_stopped_by_order) lets a bound reminder through only while ALL of this holds at the moment of sending.
-- Off by default per account (reminder_after_confirm). Without the flag every function below answers exactly as before.
SET lock_timeout = '5s';

ALTER TABLE public.account_flow_followup_settings ADD COLUMN IF NOT EXISTS reminder_after_confirm boolean NOT NULL DEFAULT false;
ALTER TABLE public.flow_runs ADD COLUMN IF NOT EXISTS order_id uuid REFERENCES public.order_confirmations(id) ON DELETE SET NULL;
ALTER TABLE public.flow_runs ADD COLUMN IF NOT EXISTS ended_by_user_id uuid;
CREATE INDEX IF NOT EXISTS idx_flow_runs_order ON public.flow_runs (order_id) WHERE order_id IS NOT NULL AND status = 'active';

CREATE OR REPLACE FUNCTION public.flow_reminder_enabled(p_account uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT EXISTS (SELECT 1 FROM account_flow_followup_settings s WHERE s.account_id = p_account AND s.mode IN ('on', 'draining') AND s.reminder_after_confirm)
     AND COALESCE((SELECT ps.order_payments_enabled FROM order_payment_settings ps WHERE ps.account_id = p_account), false)
$$;

-- Open = confirmed, not cancelled, confirmed payments below the price.
CREATE OR REPLACE FUNCTION public.flow_reminder_order_open(p_account uuid, p_order uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1 FROM order_confirmations o JOIN order_financials f ON f.order_id = o.id AND f.account_id = o.account_id
     WHERE o.id = p_order AND o.account_id = p_account AND f.financial_status <> 'paid' AND f.paid_confirmed < o.price
       AND NOT EXISTS (SELECT 1 FROM order_cancellations c WHERE c.order_id = o.id AND c.account_id = o.account_id))
$$;

CREATE OR REPLACE FUNCTION public.flow_reminder_may_continue(p_account uuid, p_run uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT COALESCE((SELECT r.lane = 'reminder' AND r.order_id IS NOT NULL AND public.flow_reminder_enabled(p_account) AND public.flow_reminder_order_open(p_account, r.order_id)
                     FROM flow_runs r WHERE r.id = p_run AND r.account_id = p_account), false)
$$;

-- The contact's single open order, or NULL when there are none or several (no reliable association: nothing is guessed).
CREATE OR REPLACE FUNCTION public.flow_reminder_sole_open_order(p_account uuid, p_contact uuid) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT CASE WHEN count(*) = 1 THEN (array_agg(o.id))[1] END
    FROM order_confirmations o
   WHERE o.account_id = p_account AND o.contact_id = p_contact AND public.flow_reminder_order_open(p_account, o.id)
$$;

CREATE OR REPLACE FUNCTION public.flow_reminder_bind() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NEW.lane = 'reminder' AND NEW.order_id IS NULL AND NEW.status = 'active' AND NEW.contact_id IS NOT NULL AND public.flow_reminder_enabled(NEW.account_id) THEN
    NEW.order_id := public.flow_reminder_sole_open_order(NEW.account_id, NEW.contact_id);
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS flow_runs_reminder_bind ON public.flow_runs;
CREATE TRIGGER flow_runs_reminder_bind BEFORE INSERT OR UPDATE OF lane ON public.flow_runs FOR EACH ROW EXECUTE FUNCTION public.flow_reminder_bind();

-- A run bound to an order stops when the order is paid up or cancelled. Same transaction as the payment / cancellation.
CREATE OR REPLACE FUNCTION public.flow_reminder_order_closed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_order uuid; v_reason text;
BEGIN
  IF TG_TABLE_NAME = 'order_cancellations' THEN v_order := NEW.order_id; v_reason := 'reminder_order_cancelled';
  ELSIF NEW.financial_status = 'paid' AND OLD.financial_status <> 'paid' THEN v_order := NEW.order_id; v_reason := 'reminder_paid';
  ELSE RETURN NEW; END IF;
  UPDATE flow_runs SET status = 'paused_by_agent', ended_at = clock_timestamp(), end_reason = v_reason, wait_until = NULL, wait_node_key = NULL, wait_claim_token = NULL, wait_claimed_at = NULL
   WHERE order_id = v_order AND status = 'active';
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS order_financials_stop_reminder ON public.order_financials;
CREATE TRIGGER order_financials_stop_reminder AFTER UPDATE ON public.order_financials FOR EACH ROW EXECUTE FUNCTION public.flow_reminder_order_closed();
DROP TRIGGER IF EXISTS order_cancellations_stop_reminder ON public.order_cancellations;
CREATE TRIGGER order_cancellations_stop_reminder AFTER INSERT ON public.order_cancellations FOR EACH ROW EXECUTE FUNCTION public.flow_reminder_order_closed();

-- Confirmation: identical to 20261120000000 except the two marked blocks.
CREATE OR REPLACE FUNCTION public.stop_contact_automations_for_order(p_account UUID, p_contact UUID, p_actor UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_now TIMESTAMPTZ := clock_timestamp();
  v_order uuid;
BEGIN
  IF p_contact IS NULL THEN RETURN FALSE; END IF;
  PERFORM 1 FROM contacts WHERE id = p_contact AND account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN RETURN FALSE; END IF;

  INSERT INTO contact_automation_settings (contact_id, account_id, keyword_automations_paused, order_stop_at, updated_at, updated_by_user_id)
  VALUES (p_contact, p_account, TRUE, v_now, v_now, p_actor)
  ON CONFLICT (contact_id) DO UPDATE
    SET keyword_automations_paused = TRUE, order_stop_at = EXCLUDED.order_stop_at,
        updated_at = EXCLUDED.updated_at, updated_by_user_id = EXCLUDED.updated_by_user_id;

  -- (new) a reminder that has no order yet belongs to the order just confirmed, only when that is the contact's one open order.
  IF public.flow_reminder_enabled(p_account) THEN
    v_order := public.flow_reminder_sole_open_order(p_account, p_contact);
    IF v_order IS NOT NULL THEN
      UPDATE flow_runs SET order_id = v_order WHERE account_id = p_account AND contact_id = p_contact AND status = 'active' AND lane = 'reminder' AND order_id IS NULL;
    END IF;
  END IF;

  -- (changed) a reminder bound to an order that still has a balance is the only run that survives.
  UPDATE flow_runs SET status = 'paused_by_agent', ended_at = v_now, end_reason = 'order_confirmed'
   WHERE account_id = p_account AND contact_id = p_contact AND status = 'active'
     AND NOT public.flow_reminder_may_continue(p_account, id);

  UPDATE automation_pending_executions SET status = 'done'
   WHERE account_id = p_account AND contact_id = p_contact AND status IN ('pending', 'running');

  RETURN TRUE;
END;
$$;

-- The send fence: unchanged except that a reminder allowed to continue is not stopped. Evaluated again at every send.
CREATE OR REPLACE FUNCTION public.flow_run_stopped_by_order(p_account UUID, p_contact UUID, p_run UUID)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT NOT public.flow_reminder_may_continue(p_account, p_run) AND EXISTS (
    SELECT 1
      FROM contact_automation_settings s
     WHERE s.contact_id = p_contact AND s.account_id = p_account AND s.order_stop_at IS NOT NULL
       AND ((s.keyword_automations_paused AND s.updated_at = s.order_stop_at)
            OR EXISTS (SELECT 1 FROM flow_runs r WHERE r.id = p_run AND r.account_id = p_account AND r.started_at <= s.order_stop_at))
  );
$$;

REVOKE ALL ON FUNCTION public.flow_reminder_enabled(uuid), public.flow_reminder_order_open(uuid, uuid), public.flow_reminder_may_continue(uuid, uuid),
  public.flow_reminder_sole_open_order(uuid, uuid), public.flow_reminder_bind(), public.flow_reminder_order_closed() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.flow_reminder_may_continue(uuid, uuid), public.flow_reminder_enabled(uuid) TO service_role;
REVOKE ALL ON FUNCTION public.stop_contact_automations_for_order(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.stop_contact_automations_for_order(UUID, UUID, UUID) TO service_role;
REVOKE ALL ON FUNCTION public.flow_run_stopped_by_order(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.flow_run_stopped_by_order(UUID, UUID, UUID) TO service_role;
RESET lock_timeout;
