-- ============================================================
-- 20261212000000_shalom_pickup_advisor_notice
--
-- Fase 3 · F3-02B: ONE internal notification to the commercial advisor of an order that is not picked up at Shalom at D+16.
-- Depends on 20261211000000 (F3-02A). Additive: two new tables, one new function and one more allowed value of notifications.type.
--
-- NOTHING RUNS BY ITSELF: no cron, route, trigger or application call; one explicit service-role call run_shalom_pickup_advisor_notices(account).
-- It needs ALL of: logistics_mvp_enabled, shalom_tracking_enabled, its OWN switch (off by default) and notify_from (no default). It does not
-- depend on the F3-02A detector switch.
--
-- Eligibility is NOT redefined here: it is the outcome 'eligible' of the F3-02A evaluation (unambiguous Shalom date, D+16, Shalom confirmed
-- still at destination, no ambiguous guide, not picked up / cancelled / closed).
--
-- Only an in-app notification, only to the advisor: no WhatsApp, no provider, nothing to Logistics, Supervisor or the customer. The
-- notification links to no conversation, contact or order and grants no access. The day-15 alert and the day-20 mark are not touched.
-- ============================================================

CREATE TABLE IF NOT EXISTS public.shalom_pickup_advisor_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  -- Arrivals before this never produce a notice (no backlog by accident). NULL = nothing is sent.
  notify_from TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by UUID
);

-- Evidence and deduplication. Append-only: one row per notice written, or per reason why one could not be written.
CREATE TABLE IF NOT EXISTS public.shalom_pickup_advisor_notices (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id UUID NOT NULL,
  -- Stable identifier of the event: the order and the guide (hash) whose term expired.
  event_key TEXT NOT NULL,
  channel TEXT NOT NULL DEFAULT 'in_app',
  status TEXT NOT NULL,
  recipient_user_id UUID,
  skip_reason TEXT,
  -- The row written in `notifications` (no FK: the recipient's rows can disappear with the user; this evidence stays).
  notification_id UUID,
  arrival_date DATE NOT NULL,
  due_date DATE NOT NULL,
  guide_masked TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT shalom_pickup_advisor_notices_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT shalom_pickup_advisor_notices_channel CHECK (channel = 'in_app'),
  CONSTRAINT shalom_pickup_advisor_notices_reason CHECK (skip_reason IS NULL OR skip_reason IN ('no_advisor', 'not_member', 'not_commercial')),
  CONSTRAINT shalom_pickup_advisor_notices_shape CHECK (
    (status = 'sent' AND recipient_user_id IS NOT NULL AND notification_id IS NOT NULL AND skip_reason IS NULL)
    OR (status = 'skipped' AND notification_id IS NULL AND skip_reason IS NOT NULL))
);
-- THE deduplication: one notice per event, recipient and channel, whatever the number of runs or workers.
CREATE UNIQUE INDEX IF NOT EXISTS shalom_pickup_advisor_notices_sent_once
  ON public.shalom_pickup_advisor_notices (account_id, event_key, recipient_user_id, channel) WHERE status = 'sent';
CREATE UNIQUE INDEX IF NOT EXISTS shalom_pickup_advisor_notices_skipped_once
  ON public.shalom_pickup_advisor_notices (account_id, event_key, skip_reason, channel) WHERE status = 'skipped';

ALTER TABLE public.shalom_pickup_advisor_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shalom_pickup_advisor_notices ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shalom_pickup_advisor_settings, public.shalom_pickup_advisor_notices FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.shalom_pickup_advisor_settings, public.shalom_pickup_advisor_notices TO authenticated, service_role;
GRANT INSERT, UPDATE ON public.shalom_pickup_advisor_settings TO service_role;
-- same people who read shipment tracking (logistics / supervisor): the commercial area gains nothing
DROP POLICY IF EXISTS shalom_pickup_advisor_settings_select ON public.shalom_pickup_advisor_settings;
CREATE POLICY shalom_pickup_advisor_settings_select ON public.shalom_pickup_advisor_settings FOR SELECT USING (public.order_shipments_access(account_id));
DROP POLICY IF EXISTS shalom_pickup_advisor_notices_select ON public.shalom_pickup_advisor_notices;
CREATE POLICY shalom_pickup_advisor_notices_select ON public.shalom_pickup_advisor_notices FOR SELECT USING (public.order_shipments_access(account_id));

DROP TRIGGER IF EXISTS shalom_pickup_advisor_notices_guard ON public.shalom_pickup_advisor_notices;
CREATE TRIGGER shalom_pickup_advisor_notices_guard BEFORE UPDATE OR DELETE ON public.shalom_pickup_advisor_notices
  FOR EACH ROW EXECUTE FUNCTION public.order_shipments_append_only_guard();

-- The existing in-app notification system: one more type. It must carry no link at all.
-- Both constraints are added NOT VALID (checked for every new or changed row, no full-table scan under the lock) and validated in the NEXT migration,
-- 20261212000001, in its own transaction (VALIDATE takes SHARE UPDATE EXCLUSIVE, which does not block writes). Verified on disposable CI (run 47365111125).
ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_type_check;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_type_check
  CHECK (type IN ('conversation_assigned', 'shipment_destination_alert', 'shalom_pickup_advisor')) NOT VALID;
ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_pickup_advisor_unlinked;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_pickup_advisor_unlinked
  CHECK (type <> 'shalom_pickup_advisor' OR (conversation_id IS NULL AND contact_id IS NULL AND order_id IS NULL AND actor_user_id IS NULL)) NOT VALID;

-- ---------------------------------------------------------------
-- One explicit run for one account. p_limit bounds the orders processed (notified or recorded as skipped).
-- Order of locks: account (one run at a time), then for each order the shipment lock used by tracking and the order row (conflicts with
-- cancellation and edits). Eligibility and recipient are read AGAIN after the locks, so nothing that changed meanwhile is notified.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.run_shalom_pickup_advisor_notices(p_account UUID, p_limit INTEGER DEFAULT 100, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_cfg public.shalom_pickup_advisor_settings%ROWTYPE;
  v_ids UUID[] := ARRAY[]::UUID[];
  v_notification UUID;
  v_rows INTEGER;
  v_sent INTEGER := 0;
  v_skipped INTEGER := 0;
  v_more BOOLEAN := FALSE;
  c RECORD;
BEGIN
  IF p_account IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 500 OR p_now IS NULL THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_cfg FROM public.shalom_pickup_advisor_settings x WHERE x.account_id = p_account;
  IF v_cfg.enabled IS NOT TRUE
     OR NOT EXISTS (SELECT 1 FROM public.order_integration_settings o WHERE o.account_id = p_account AND o.logistics_mvp_enabled) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'disabled');
  END IF;
  IF v_cfg.notify_from IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'notify_from_required');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.order_shipment_settings s WHERE s.account_id = p_account AND s.shalom_tracking_enabled) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'source_disabled');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('shalom_pickup_advisor:' || p_account::text, 0));

  -- candidates: eligible and nothing recorded yet for what would be recorded now
  FOR c IN
    SELECT e.order_id
      FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) e
      JOIN public.order_confirmations o ON o.id = e.order_id AND o.account_id = p_account
      LEFT JOIN public.profiles p ON p.user_id = o.seller_user_id AND p.account_id = p_account
     WHERE e.outcome = 'eligible' AND e.entered_at >= v_cfg.notify_from
       AND NOT EXISTS (
             SELECT 1 FROM public.shalom_pickup_advisor_notices n
              WHERE n.account_id = p_account AND n.event_key = 'no_pickup_d16:' || e.order_id || ':' || e.guide_hash AND n.channel = 'in_app'
                AND ((n.status = 'sent' AND n.recipient_user_id = o.seller_user_id)
                  OR (n.status = 'skipped' AND n.skip_reason = CASE
                        WHEN o.seller_user_id IS NULL THEN 'no_advisor'
                        WHEN p.user_id IS NULL THEN 'not_member'
                        WHEN p.operational_role IS DISTINCT FROM 'commercial' OR p.account_role NOT IN ('owner', 'admin', 'agent') THEN 'not_commercial'
                      END)))
     ORDER BY e.arrival_date, e.order_id
     LIMIT p_limit + 1
  LOOP
    IF cardinality(v_ids) >= p_limit THEN
      v_more := TRUE;
      EXIT;
    END IF;
    v_ids := v_ids || c.order_id;
  END LOOP;

  -- lock in a stable order
  FOR c IN SELECT x AS order_id FROM unnest(v_ids) x ORDER BY x LOOP
    PERFORM public.order_shipments_lock(c.order_id);
    PERFORM 1 FROM public.order_confirmations o WHERE o.id = c.order_id AND o.account_id = p_account FOR SHARE;
  END LOOP;

  -- second reading, after the locks: this one decides
  FOR c IN
    SELECT e.order_id, e.guide_hash, e.guide_masked, e.arrival_date, e.due_date, o.customer_name, o.seller_user_id,
           'no_pickup_d16:' || e.order_id || ':' || e.guide_hash AS event_key,
           CASE
             WHEN o.seller_user_id IS NULL THEN 'no_advisor'
             WHEN p.user_id IS NULL THEN 'not_member'
             WHEN p.operational_role IS DISTINCT FROM 'commercial' OR p.account_role NOT IN ('owner', 'admin', 'agent') THEN 'not_commercial'
           END AS skip_reason
      FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) e
      JOIN public.order_confirmations o ON o.id = e.order_id AND o.account_id = p_account
      LEFT JOIN public.profiles p ON p.user_id = o.seller_user_id AND p.account_id = p_account
     WHERE e.outcome = 'eligible' AND e.entered_at >= v_cfg.notify_from AND e.order_id = ANY (v_ids)
     ORDER BY e.arrival_date, e.order_id
  LOOP
    IF c.skip_reason IS NOT NULL THEN
      INSERT INTO public.shalom_pickup_advisor_notices
        (account_id, order_id, event_key, status, recipient_user_id, skip_reason, arrival_date, due_date, guide_masked)
      VALUES
        (p_account, c.order_id, c.event_key, 'skipped', c.seller_user_id, c.skip_reason, c.arrival_date, c.due_date, c.guide_masked)
      ON CONFLICT DO NOTHING;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      v_skipped := v_skipped + v_rows;
    ELSE
      -- the evidence row and the notification are written together or not at all
      v_notification := gen_random_uuid();
      INSERT INTO public.shalom_pickup_advisor_notices
        (account_id, order_id, event_key, status, recipient_user_id, notification_id, arrival_date, due_date, guide_masked)
      VALUES
        (p_account, c.order_id, c.event_key, 'sent', c.seller_user_id, v_notification, c.arrival_date, c.due_date, c.guide_masked)
      ON CONFLICT DO NOTHING;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows = 1 THEN
        INSERT INTO public.notifications (id, account_id, user_id, type, title, body)
        VALUES (v_notification, p_account, c.seller_user_id, 'shalom_pickup_advisor', 'Pedido sin recoger en Shalom',
                'El pedido de ' || COALESCE(NULLIF(btrim(c.customer_name), ''), 'un cliente') || ' llegó a la agencia el '
                || to_char(c.arrival_date, 'DD/MM/YYYY') || ' y sigue sin recoger. Coordina con Logística.');
        v_sent := v_sent + 1;
      END IF;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('ok', TRUE, 'sent', v_sent, 'skipped', v_skipped, 'has_more', v_more);
END; $$;
ALTER FUNCTION public.run_shalom_pickup_advisor_notices(UUID, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.run_shalom_pickup_advisor_notices(UUID, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_shalom_pickup_advisor_notices(UUID, INTEGER, TIMESTAMPTZ) TO service_role;
