-- CI FIXTURE: verbatim copy of ops/cpu01-cpu02/migrations/20261226000002 (PR #296), the conversations_select installed in production.
-- CPU-02: conversations SELECT policy with a per-statement caller context. Same rows as
--   is_account_member(account_id) AND conversation_operational_access(account_id, id)   (installed original, checked below).
-- Adds schema wacrm_rls_ctx (3 SECURITY DEFINER helpers owned by postgres, search_path pinned, no PUBLIC grant, no caller-supplied context: every
-- identity comes from auth.uid()) and changes ONLY the USING expression of conversations_select. UPDATE / DELETE / INSERT policies, messages, routing,
-- reactions and Realtime publications are untouched. ALTER POLICY takes ShareUpdateExclusiveLock (reads and writes of conversations continue).
-- Rollback: ops/cpu01-cpu02/rollback/20261226000002_cpu02_rollback.sql (independent of CPU-01).
begin;
set local lock_timeout = '2s';
set local statement_timeout = '30s';
do $guard$
declare
  v_qual text; v_cmd "char"; v_roles text; v_rls boolean; v_owner text; v_perm boolean;
begin
  select pg_get_expr(pol.polqual, pol.polrelid), pol.polcmd, pol.polroles::regrole[]::text, c.relrowsecurity, pg_get_userbyid(c.relowner), pol.polpermissive
    into v_qual, v_cmd, v_roles, v_rls, v_owner, v_perm
    from pg_policy pol join pg_class c on c.oid = pol.polrelid
   where pol.polrelid = 'public.conversations'::regclass and pol.polname = 'conversations_select';
  if v_qual is null then raise exception 'CPU-02 guard: policy conversations_select not found'; end if;
  if v_cmd <> 'r' or v_roles <> '{-}' or not v_rls or v_owner <> 'postgres' or not v_perm then
    raise exception 'CPU-02 guard: unexpected policy shape (cmd %, roles %, rls %, owner %, permissive %)', v_cmd, v_roles, v_rls, v_owner, v_perm;
  end if;
  if v_qual = '(is_account_member(account_id) AND conversation_operational_access(account_id, id))' then
    raise notice 'CPU-02 guard: policy is at the original definition';
  elsif v_qual like '%wacrm_rls_ctx.%' then
    raise notice 'CPU-02 guard: policy already uses the cached caller context';
  else
    raise exception 'CPU-02 guard: conversations_select is neither the expected original nor the target: %', v_qual;
  end if;
  if to_regprocedure('public.is_account_member(uuid,account_role_enum)') is null or to_regprocedure('public.conversation_operational_access(uuid,uuid)') is null
     or to_regclass('public.profiles') is null or to_regclass('public.order_integration_settings') is null or to_regclass('public.conversation_routing') is null then
    raise exception 'CPU-02 guard: a dependency of the policy is missing';
  end if;
end
$guard$;
create schema if not exists wacrm_rls_ctx;
revoke all on schema wacrm_rls_ctx from public;
-- anon needs USAGE and EXECUTE only so that evaluating the policy for a signed-out request yields "no rows" instead of "permission denied"
-- (the same reason public.conversation_operational_access is granted to anon). Both functions answer nothing to anon.
grant usage on schema wacrm_rls_ctx to anon, authenticated;

-- The caller's own account and how the policy must treat them, once per statement (used inside uncorrelated sub-selects).
-- NULL / 'none' for anyone who is not a member of an account (signed out, no profile), and for an operational area without access.
create or replace function wacrm_rls_ctx.caller_account()
returns uuid
language sql stable security definer
set search_path = public, pg_temp
as $$
  select p.account_id from public.profiles p where p.user_id = auth.uid() and p.account_role is not null limit 1
$$;

-- 'all'   : every conversation of the caller's account (flag OFF, or supervisor);
-- 'stage' : commercial / logistics, decided per conversation by stage_visible;
-- 'none'  : no access.
create or replace function wacrm_rls_ctx.caller_mode()
returns text
language sql stable security definer
set search_path = public, pg_temp
as $$
  select coalesce((
    select case
      when not coalesce(s.logistics_mvp_enabled, false) then 'all'
      when p.operational_role = 'supervisor' then 'all'
      when p.operational_role in ('commercial', 'logistics') then 'stage'
      else 'none'
    end
    from public.profiles p
    left join public.order_integration_settings s on s.account_id = p.account_id
    where p.user_id = auth.uid() and p.account_role is not null
    limit 1
  ), 'none')
$$;

-- Per-row part for operational areas that depend on the routing stage. Same answer as
-- is_account_member(account) AND conversation_operational_access(account, conversation), derived from auth.uid() inside; for anyone who is
-- not a member of p_account_id (other accounts, signed out) it is always false, so it cannot be used to probe routing of other accounts.
create or replace function wacrm_rls_ctx.stage_visible(p_account_id uuid, p_conversation_id uuid)
returns boolean
language sql stable security definer
set search_path = public, pg_temp
as $$
  select coalesce((
    select case
      when not coalesce(s.logistics_mvp_enabled, false) then true
      when p.operational_role = 'supervisor' then true
      when p.operational_role = 'commercial' then coalesce(r.stage, 'commercial') in ('commercial', 'shared')
      when p.operational_role = 'logistics' then coalesce(r.stage, 'commercial') in ('logistics', 'shared')
      else false
    end
    from public.profiles p
    left join public.order_integration_settings s on s.account_id = p_account_id
    left join public.conversation_routing r on r.conversation_id = p_conversation_id and r.account_id = p_account_id
    where auth.uid() is not null and p_account_id is not null
      and p.user_id = auth.uid() and p.account_id = p_account_id and p.account_role is not null
  ), false)
$$;

revoke all on function wacrm_rls_ctx.caller_account() from public;
revoke all on function wacrm_rls_ctx.caller_mode() from public;
revoke all on function wacrm_rls_ctx.stage_visible(uuid, uuid) from public;
grant execute on function wacrm_rls_ctx.caller_account() to anon, authenticated;
grant execute on function wacrm_rls_ctx.caller_mode() to anon, authenticated;
grant execute on function wacrm_rls_ctx.stage_visible(uuid, uuid) to anon, authenticated;

alter policy conversations_select on public.conversations using (
  account_id = (select wacrm_rls_ctx.caller_account())
  and case (select wacrm_rls_ctx.caller_mode())
        when 'all' then true
        when 'stage' then wacrm_rls_ctx.stage_visible(account_id, id)
        else false
      end
);
commit;
