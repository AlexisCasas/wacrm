-- Rollback of CALL-ROUTE-01. Roll the APPLICATION back first: it reads these columns.
-- Drops the routing trigger and its audit columns (the recorded decisions are lost). Calls, orders and conversations are untouched.
BEGIN;
SET LOCAL lock_timeout = '5s';
DROP POLICY IF EXISTS message_reactions_select_live_call ON public.message_reactions;
DROP POLICY IF EXISTS messages_select_live_call ON public.messages;
DROP POLICY IF EXISTS conversations_select_live_call ON public.conversations;
DROP FUNCTION IF EXISTS public.live_call_conversation_ids();
DROP TRIGGER IF EXISTS whatsapp_call_sessions_route_inbound ON public.whatsapp_call_sessions;
DROP FUNCTION IF EXISTS public.whatsapp_call_route_inbound();
DROP FUNCTION IF EXISTS public.contact_has_active_order(uuid, uuid);
ALTER TABLE public.whatsapp_call_sessions
  DROP COLUMN IF EXISTS inbound_route,
  DROP COLUMN IF EXISTS inbound_route_reason,
  DROP COLUMN IF EXISTS inbound_routed_at;
COMMIT;
