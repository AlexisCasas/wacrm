-- ============================================================
-- 20270225000000_whatsapp_call_inbound_routing  (CALL-ROUTE-01)
--
-- Which operational profile receives an INCOMING WhatsApp call:
--   * the chat's contact has at least one ACTIVE order  -> 'logistics'
--   * no orders, or every order is finished             -> 'commercial'
--   * it cannot be told safely                          -> NULL: the behaviour before this migration (Logistics/Supervisor)
--
-- ACTIVE order = the "operative / open order" WACRM already uses (close_order_administratively, resume_contact_after_admin_close):
-- not administratively closed, not cancelled, not excluded from the list, not delivered by the carrier and without a manual delivery.
--
-- Decided ONCE, when the call session learns it is incoming, and immutable afterwards: an order finished during a call, a Meta
-- retry or any later update never moves it. Outgoing calls are never routed. Calls that already existed keep NULL.
-- Additive: no existing row is updated; no conversation or order is touched.
-- ============================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

ALTER TABLE public.whatsapp_call_sessions
  ADD COLUMN IF NOT EXISTS inbound_route text
    CHECK (inbound_route IS NULL OR inbound_route IN ('commercial', 'logistics')),
  ADD COLUMN IF NOT EXISTS inbound_route_reason text
    CHECK (inbound_route_reason IS NULL OR inbound_route_reason IN ('active_order', 'no_active_order', 'contact_unresolved', 'order_lookup_failed')),
  ADD COLUMN IF NOT EXISTS inbound_routed_at timestamptz;

CREATE OR REPLACE FUNCTION public.contact_has_active_order(p_account uuid, p_contact uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1 FROM order_confirmations o
     WHERE o.account_id = p_account
       AND (o.contact_id = p_contact
            OR o.conversation_id IN (SELECT v.id FROM conversations v WHERE v.account_id = p_account AND v.contact_id = p_contact))
       AND NOT EXISTS (SELECT 1 FROM order_admin_closures c WHERE c.order_id = o.id)
       AND NOT EXISTS (SELECT 1 FROM order_cancellations c WHERE c.order_id = o.id)
       AND NOT EXISTS (SELECT 1 FROM confirmed_order_list_exclusions x WHERE x.order_id = o.id AND x.account_id = o.account_id)
       AND NOT EXISTS (SELECT 1 FROM order_shipments sh WHERE sh.order_id = o.id AND (sh.logistic_status = 'delivered' OR sh.tracking_state = 'delivered'))
       AND NOT EXISTS (SELECT 1 FROM order_manual_deliveries d WHERE d.order_id = o.id)
  )
$$;

CREATE OR REPLACE FUNCTION public.whatsapp_call_route_inbound()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    -- Already decided, or already incoming before this update (a call in progress when routing was installed): keep it.
    IF OLD.inbound_route_reason IS NOT NULL OR OLD.direction IS NOT DISTINCT FROM 'USER_INITIATED' THEN
      NEW.inbound_route := OLD.inbound_route;
      NEW.inbound_route_reason := OLD.inbound_route_reason;
      NEW.inbound_routed_at := OLD.inbound_routed_at;
      RETURN NEW;
    END IF;
  END IF;

  NEW.inbound_route := NULL;
  NEW.inbound_route_reason := NULL;
  NEW.inbound_routed_at := NULL;
  IF NEW.direction IS DISTINCT FROM 'USER_INITIATED' THEN
    RETURN NEW;
  END IF;

  IF NEW.contact_id IS NULL THEN
    NEW.inbound_route_reason := 'contact_unresolved';
  ELSE
    -- A failed lookup must never lose the call nor guess a profile.
    BEGIN
      IF public.contact_has_active_order(NEW.account_id, NEW.contact_id) THEN
        NEW.inbound_route := 'logistics';
        NEW.inbound_route_reason := 'active_order';
      ELSE
        NEW.inbound_route := 'commercial';
        NEW.inbound_route_reason := 'no_active_order';
      END IF;
    EXCEPTION WHEN OTHERS THEN
      NEW.inbound_route := NULL;
      NEW.inbound_route_reason := 'order_lookup_failed';
      RAISE WARNING 'whatsapp call routing: order lookup failed (%)', SQLSTATE;
    END;
  END IF;
  NEW.inbound_routed_at := clock_timestamp();
  RETURN NEW;
END $$;

ALTER FUNCTION public.contact_has_active_order(uuid, uuid) OWNER TO postgres;
ALTER FUNCTION public.whatsapp_call_route_inbound() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.contact_has_active_order(uuid, uuid), public.whatsapp_call_route_inbound() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.contact_has_active_order(uuid, uuid) TO service_role;

DROP TRIGGER IF EXISTS whatsapp_call_sessions_route_inbound ON public.whatsapp_call_sessions;
CREATE TRIGGER whatsapp_call_sessions_route_inbound
  BEFORE INSERT OR UPDATE ON public.whatsapp_call_sessions
  FOR EACH ROW EXECUTE FUNCTION public.whatsapp_call_route_inbound();

-- Temporary READ access to the chat of a live incoming call, for the profile that call was routed to. The routing follows the orders while chat
-- visibility follows conversation_routing.stage, so the two can disagree; without this the recipient could not open the chat to answer.
-- Nothing here grants insert, update, delete or assignment.
CREATE OR REPLACE FUNCTION public.live_call_conversation_ids()
RETURNS SETOF uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT s.conversation_id
    FROM public.profiles p
    JOIN public.whatsapp_call_sessions s ON s.account_id = p.account_id AND s.inbound_route = p.operational_role::text
   WHERE p.user_id = auth.uid()
     AND p.account_role::text IN ('owner', 'admin', 'agent')
     AND s.direction = 'USER_INITIATED'
     AND s.conversation_id IS NOT NULL
     -- the age limits close the access even if Meta's terminate event is lost
     AND ((s.state IN ('offered', 'ringing', 'connecting') AND s.created_at > now() - interval '5 minutes')
       OR (s.state = 'connected' AND s.created_at > now() - interval '4 hours'))
$$;

REVOKE ALL ON FUNCTION public.live_call_conversation_ids() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.live_call_conversation_ids() TO authenticated, service_role;

-- ARRAY(SELECT ...) is uncorrelated: evaluated once per statement, not once per row.
-- conversations: the check goes INSIDE conversations_select, after its account condition. As a separate permissive policy it is OR-ed
-- with the whole expression, the account index is lost and the inbox list went from 3 ms to 1.7 s in production (2026-12-24).
-- Production runs a different conversations_select (CPU-02) than this tree; only those two exact definitions are accepted.
DROP POLICY IF EXISTS conversations_select_live_call ON public.conversations;
DO $policy$
DECLARE q text;
BEGIN
  SELECT regexp_replace(pg_get_expr(polqual, polrelid), '\s+', ' ', 'g') INTO q
    FROM pg_policy WHERE polrelid = 'public.conversations'::regclass AND polname = 'conversations_select';
  IF q LIKE '%live_call_conversation_ids%' THEN
    RETURN;
  ELSIF q = '(is_account_member(account_id) AND conversation_operational_access(account_id, id))' THEN
    ALTER POLICY conversations_select ON public.conversations USING (
      is_account_member(account_id)
      AND (conversation_operational_access(account_id, id) OR id = ANY (ARRAY(SELECT public.live_call_conversation_ids()))));
  ELSIF q = '((account_id = ( SELECT wacrm_rls_ctx.caller_account() AS caller_account)) AND CASE ( SELECT wacrm_rls_ctx.caller_mode() AS caller_mode) WHEN ''all''::text THEN true WHEN ''stage''::text THEN wacrm_rls_ctx.stage_visible(account_id, id) ELSE false END)' THEN
    ALTER POLICY conversations_select ON public.conversations USING (
      account_id = (SELECT wacrm_rls_ctx.caller_account())
      AND (CASE (SELECT wacrm_rls_ctx.caller_mode())
             WHEN 'all' THEN true
             WHEN 'stage' THEN wacrm_rls_ctx.stage_visible(account_id, id)
             ELSE false
           END
           OR id = ANY (ARRAY(SELECT public.live_call_conversation_ids()))));
  ELSE
    RAISE EXCEPTION 'CALL-ROUTE-01: unexpected conversations_select, nothing applied: %', q;
  END IF;
END $policy$;

-- messages and reactions already combine two permissive policies (select + modify); adding a third term does not change their plan.
DROP POLICY IF EXISTS messages_select_live_call ON public.messages;
CREATE POLICY messages_select_live_call ON public.messages FOR SELECT TO authenticated
  USING (conversation_id = ANY (ARRAY(SELECT public.live_call_conversation_ids())));

DROP POLICY IF EXISTS message_reactions_select_live_call ON public.message_reactions;
CREATE POLICY message_reactions_select_live_call ON public.message_reactions FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.messages m
                  WHERE m.id = message_reactions.message_id
                    AND m.conversation_id = ANY (ARRAY(SELECT public.live_call_conversation_ids()))));

COMMIT;
