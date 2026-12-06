-- CPU-02 rollback: restore the original conversations_select policy, then remove the helpers. Independent of CPU-01.
-- The policy is restored BEFORE the helpers are dropped (the policy depends on them); DROP without CASCADE refuses if anything else uses them.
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

alter policy conversations_select on public.conversations using (
  is_account_member(account_id) AND conversation_operational_access(account_id, id)
);
drop function if exists wacrm_rls_ctx.stage_visible(uuid, uuid);
drop function if exists wacrm_rls_ctx.caller_mode();
drop function if exists wacrm_rls_ctx.caller_account();
drop schema if exists wacrm_rls_ctx;
commit;
