-- Restores the message and automation-log policies of 20261204000001 / 017.
BEGIN;
SET LOCAL lock_timeout = '2s';
SET LOCAL search_path = public, pg_temp;
DROP POLICY IF EXISTS messages_insert ON public.messages;
DROP POLICY IF EXISTS messages_update ON public.messages;
DROP POLICY IF EXISTS messages_delete ON public.messages;
DROP POLICY IF EXISTS messages_modify ON public.messages;
CREATE POLICY messages_modify ON public.messages FOR ALL USING (EXISTS (
      SELECT 1 FROM public.conversations c WHERE c.id = messages.conversation_id
        AND public.is_account_member(c.account_id, 'agent') AND public.conversation_operational_access(c.account_id, c.id)))
  WITH CHECK (EXISTS (
      SELECT 1 FROM public.conversations c WHERE c.id = messages.conversation_id
        AND public.is_account_member(c.account_id, 'agent') AND public.conversation_operational_access(c.account_id, c.id)));
ALTER POLICY messages_select ON public.messages USING (EXISTS (
  SELECT 1 FROM public.conversations c WHERE c.id = messages.conversation_id
    AND public.is_account_member(c.account_id) AND public.conversation_operational_access(c.account_id, c.id)));
ALTER POLICY automation_logs_select ON public.automation_logs USING (public.is_account_member(account_id));
COMMIT;
