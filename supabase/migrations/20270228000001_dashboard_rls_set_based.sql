-- WACRM-PERF-03: the dashboard reads of messages and automation_logs hit statement_timeout. messages_select and messages_modify (FOR ALL,
-- so evaluated on reads too) called is_account_member() and conversation_operational_access() for every conversation or message.
-- A message is now visible when its conversation is visible: conversations_select already decides that with a per-statement context.
-- Same rows and same writes. No new function, no new privilege. messages_select_live_call and conversations policies are unchanged.
-- CONSEQUENCE: a future change to conversations_select also changes who reads messages.
BEGIN;
SET LOCAL lock_timeout = '2s';
SET LOCAL search_path = public, pg_temp;

DO $migration$
DECLARE
  sel text; modify_q text; modify_w text; conv text;
  old_sel constant text := '(EXISTS ( SELECT 1 FROM conversations c WHERE ((c.id = messages.conversation_id) AND is_account_member(c.account_id) AND conversation_operational_access(c.account_id, c.id))))';
  old_mod constant text := '(EXISTS ( SELECT 1 FROM conversations c WHERE ((c.id = messages.conversation_id) AND is_account_member(c.account_id, ''agent''::account_role_enum) AND conversation_operational_access(c.account_id, c.id))))';
BEGIN
  SELECT regexp_replace(pg_get_expr(polqual, polrelid), '\s+', ' ', 'g') INTO sel
    FROM pg_policy WHERE polrelid = 'public.messages'::regclass AND polname = 'messages_select';
  SELECT regexp_replace(pg_get_expr(polqual, polrelid), '\s+', ' ', 'g'), regexp_replace(pg_get_expr(polwithcheck, polrelid), '\s+', ' ', 'g')
    INTO modify_q, modify_w FROM pg_policy WHERE polrelid = 'public.messages'::regclass AND polname = 'messages_modify';

  -- Delegating to conversations is only equivalent while its sole read rule is one of the known definitions.
  SELECT regexp_replace(pg_get_expr(polqual, polrelid), '\s+', ' ', 'g') INTO conv
    FROM pg_policy WHERE polrelid = 'public.conversations'::regclass AND polname = 'conversations_select';
  IF (SELECT count(*) FROM pg_policy WHERE polrelid = 'public.conversations'::regclass AND polcmd IN ('r', '*')) <> 1
     OR NOT coalesce(conv = '(is_account_member(account_id) AND (conversation_operational_access(account_id, id) OR (id = ANY (ARRAY( SELECT live_call_conversation_ids() AS live_call_conversation_ids)))))'
                     OR conv LIKE '%caller_account()%caller_mode()%stage_listed()%live_call_conversation_ids()%', false) THEN
    RAISE EXCEPTION 'WACRM-PERF-03: unexpected read rules on conversations, nothing applied: %', conv;
  END IF;

  IF modify_q IS NOT NULL THEN
    IF sel IS DISTINCT FROM old_sel OR modify_q IS DISTINCT FROM old_mod OR modify_w IS DISTINCT FROM old_mod THEN
      RAISE EXCEPTION 'WACRM-PERF-03: unexpected messages policies, nothing applied: % / % / %', sel, modify_q, modify_w;
    END IF;

    ALTER POLICY messages_select ON public.messages
      USING (EXISTS (SELECT 1 FROM public.conversations c WHERE c.id = messages.conversation_id));

    -- Writes keep the exact previous condition, no longer attached to reads.
    DROP POLICY messages_modify ON public.messages;
    CREATE POLICY messages_insert ON public.messages FOR INSERT WITH CHECK (EXISTS (
      SELECT 1 FROM public.conversations c WHERE c.id = messages.conversation_id
        AND public.is_account_member(c.account_id, 'agent') AND public.conversation_operational_access(c.account_id, c.id)));
    CREATE POLICY messages_update ON public.messages FOR UPDATE USING (EXISTS (
      SELECT 1 FROM public.conversations c WHERE c.id = messages.conversation_id
        AND public.is_account_member(c.account_id, 'agent') AND public.conversation_operational_access(c.account_id, c.id)))
      WITH CHECK (EXISTS (
      SELECT 1 FROM public.conversations c WHERE c.id = messages.conversation_id
        AND public.is_account_member(c.account_id, 'agent') AND public.conversation_operational_access(c.account_id, c.id)));
    CREATE POLICY messages_delete ON public.messages FOR DELETE USING (EXISTS (
      SELECT 1 FROM public.conversations c WHERE c.id = messages.conversation_id
        AND public.is_account_member(c.account_id, 'agent') AND public.conversation_operational_access(c.account_id, c.id)));
  END IF;

  -- Same rows as is_account_member(account_id), read once per statement. The caller's own profile row is read directly: depending on
  -- member_account_ids() would block the rollback of INBOX-RLS-01, which drops that function.
  ALTER POLICY automation_logs_select ON public.automation_logs
    USING (account_id = ANY (ARRAY(SELECT p.account_id FROM public.profiles p WHERE p.user_id = auth.uid() AND p.account_role IS NOT NULL)));
END $migration$;

COMMIT;
