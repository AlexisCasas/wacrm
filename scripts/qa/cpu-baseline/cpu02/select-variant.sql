-- CPU-02 SELECT RLS experiment, disposable GitHub Actions database only, applied after the baseline matrices; never a production migration.
-- Same rows as  is_account_member(account_id) AND conversation_operational_access(account_id, id)  (verified by the harness):
--   * the caller's account / flag / area come from uncorrelated sub-selects, evaluated once per statement;
--   * supervisors and accounts with the flag OFF need no per-row function at all;
--   * commercial and logistics keep one per-row check, derived from auth.uid() inside the function (no caller-supplied context).
-- Policy roles (public) and UPDATE / DELETE / INSERT policies, messages, reactions and Realtime are untouched.
begin;
alter policy conversations_select on public.conversations using (
  account_id = ((select cpu02_qa.caller_context()) ->> 'account_id')::uuid
  and (
    not coalesce(((select cpu02_qa.caller_context()) ->> 'logistics_enabled')::boolean, false)
    or (select cpu02_qa.caller_context()) ->> 'operational_role' = 'supervisor'
    or ((select cpu02_qa.caller_context()) ->> 'operational_role' in ('commercial', 'logistics') and cpu02_qa.stage_visible(account_id, id))
  )
);
commit;
