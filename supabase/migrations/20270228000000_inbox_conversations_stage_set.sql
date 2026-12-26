-- WACRM-PERF-02: for commercial and logistics, conversations_select called wacrm_rls_ctx.stage_visible() once per conversation, so the Inbox
-- list and searches ran it ~61k times and hit statement_timeout. The routing set is now read once per statement and probed by hash.
-- Same rows: commercial = every conversation of the account except those routed outside commercial/shared; logistics = only those routed to
-- logistics/shared. Supervisor, flag off, live-call visibility, UPDATE/DELETE/INSERT policies and stage_visible() itself are unchanged.
-- ONE new SECURITY DEFINER function (authorised by the owner, 2026-12-26). It is needed because conversation_routing's own RLS hides from a
-- commercial user exactly the rows that must be excluded. It takes no arguments and only answers about auth.uid()'s own account.
BEGIN;
SET LOCAL lock_timeout = '3s';
SET LOCAL search_path = public, pg_temp;

DO $migration$
DECLARE q text;
BEGIN
  -- A database without the production caller context (this tree's replay) has nothing to optimise.
  IF to_regprocedure('wacrm_rls_ctx.stage_visible(uuid,uuid)') IS NULL THEN RETURN; END IF;
  SELECT regexp_replace(pg_get_expr(polqual, polrelid), '\s+', ' ', 'g') INTO q
    FROM pg_policy WHERE polrelid = 'public.conversations'::regclass AND polname = 'conversations_select';
  IF q LIKE '%wacrm_rls_ctx.stage_listed()%' THEN RETURN; END IF;
  IF q <> '((account_id = ( SELECT wacrm_rls_ctx.caller_account() AS caller_account)) AND ( CASE ( SELECT wacrm_rls_ctx.caller_mode() AS caller_mode) WHEN ''all''::text THEN true WHEN ''stage''::text THEN wacrm_rls_ctx.stage_visible(account_id, id) ELSE false END OR (id = ANY (ARRAY( SELECT live_call_conversation_ids() AS live_call_conversation_ids)))))' THEN
    RAISE EXCEPTION 'WACRM-PERF-02: unexpected conversations_select, nothing applied: %', q;
  END IF;

  -- commercial: the conversations it must NOT see. logistics: the only ones it sees. Anyone else: none.
  CREATE OR REPLACE FUNCTION wacrm_rls_ctx.stage_listed() RETURNS SETOF uuid
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $fn$
    select r.conversation_id from public.profiles p join public.conversation_routing r on r.account_id = p.account_id
     where p.user_id = auth.uid() and p.account_role is not null
       and ((p.operational_role = 'commercial' and r.stage not in ('commercial', 'shared'))
         or (p.operational_role = 'logistics' and r.stage in ('logistics', 'shared')))
  $fn$;
  REVOKE ALL ON FUNCTION wacrm_rls_ctx.stage_listed() FROM PUBLIC;
  GRANT EXECUTE ON FUNCTION wacrm_rls_ctx.stage_listed() TO anon, authenticated;

  ALTER POLICY conversations_select ON public.conversations USING (
    account_id = (SELECT wacrm_rls_ctx.caller_account())
    AND (CASE (SELECT wacrm_rls_ctx.caller_mode())
           WHEN 'all' THEN true
           -- "is it listed" must equal "is the list the visible one" (true only for logistics; the profile is the caller's own row).
           WHEN 'stage' THEN (id IN (SELECT wacrm_rls_ctx.stage_listed()))
                             = (SELECT p.operational_role = 'logistics' FROM public.profiles p WHERE p.user_id = auth.uid())
           ELSE false
         END
         OR id = ANY (ARRAY(SELECT public.live_call_conversation_ids()))));
END $migration$;

COMMIT;
