-- Rollback of CALL-ROUTE-01. Roll the APPLICATION back first: it reads these columns.
-- Drops the routing trigger and its audit columns (the recorded decisions are lost). Calls, orders and conversations are untouched.
BEGIN;
SET LOCAL lock_timeout = '5s';
DROP POLICY IF EXISTS message_reactions_select_live_call ON public.message_reactions;
DROP POLICY IF EXISTS messages_select_live_call ON public.messages;
-- conversations_select goes back to the definition it had (tree or production CPU-02).
DO $policy$
DECLARE q text;
BEGIN
  SELECT pg_get_expr(polqual, polrelid) INTO q FROM pg_policy
   WHERE polrelid = 'public.conversations'::regclass AND polname = 'conversations_select';
  IF q NOT LIKE '%live_call_conversation_ids%' THEN
    RETURN;
  ELSIF q LIKE '%wacrm_rls_ctx.%' THEN
    ALTER POLICY conversations_select ON public.conversations USING (
      account_id = (SELECT wacrm_rls_ctx.caller_account())
      AND CASE (SELECT wacrm_rls_ctx.caller_mode())
            WHEN 'all' THEN true
            WHEN 'stage' THEN wacrm_rls_ctx.stage_visible(account_id, id)
            ELSE false
          END);
  ELSE
    ALTER POLICY conversations_select ON public.conversations USING (
      is_account_member(account_id) AND conversation_operational_access(account_id, id));
  END IF;
END $policy$;
DROP FUNCTION IF EXISTS public.live_call_conversation_ids();
DROP TRIGGER IF EXISTS whatsapp_call_sessions_route_inbound ON public.whatsapp_call_sessions;
DROP FUNCTION IF EXISTS public.whatsapp_call_route_inbound();
DROP FUNCTION IF EXISTS public.contact_has_active_order(uuid, uuid);
ALTER TABLE public.whatsapp_call_sessions
  DROP COLUMN IF EXISTS inbound_route,
  DROP COLUMN IF EXISTS inbound_route_reason,
  DROP COLUMN IF EXISTS inbound_routed_at;
COMMIT;
