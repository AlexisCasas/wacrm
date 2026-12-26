-- Restores conversations_select as installed before WACRM-PERF-02 and drops its helper. No data involved.
BEGIN;
SET LOCAL lock_timeout = '3s';
ALTER POLICY conversations_select ON public.conversations USING (
  account_id = (SELECT wacrm_rls_ctx.caller_account())
  AND (CASE (SELECT wacrm_rls_ctx.caller_mode())
         WHEN 'all' THEN true
         WHEN 'stage' THEN wacrm_rls_ctx.stage_visible(account_id, id)
         ELSE false
       END
       OR id = ANY (ARRAY(SELECT public.live_call_conversation_ids()))));
DROP FUNCTION IF EXISTS wacrm_rls_ctx.stage_listed();
COMMIT;
