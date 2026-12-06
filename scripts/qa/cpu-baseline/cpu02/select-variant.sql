-- CPU-02 SELECT RLS experiment, disposable GitHub Actions database only, applied after the baseline matrices; never a production migration.
-- Same rows as  is_account_member(account_id) AND conversation_operational_access(account_id, id)  (verified by the harness):
--   * the caller's account and mode (flag / area) come from two uncorrelated sub-selects, evaluated once per statement;
--   * supervisors and accounts with the flag OFF need no per-row function at all;
--   * commercial and logistics keep one per-row check, derived from auth.uid() inside the function (no caller-supplied context).
-- Policy roles (public) and UPDATE / DELETE / INSERT policies, messages, reactions and Realtime are untouched.
begin;
alter policy conversations_select on public.conversations using (
  account_id = (select cpu02_qa.caller_account())
  and case (select cpu02_qa.caller_mode())
        when 'all' then true
        when 'stage' then cpu02_qa.stage_visible(account_id, id)
        else false
      end
);
commit;
