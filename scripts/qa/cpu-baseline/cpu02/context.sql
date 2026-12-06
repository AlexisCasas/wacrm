-- CPU-02 QA ONLY (disposable CI database): helpers for the conversations SELECT experiment. No function here takes a context, role, account or
-- user from the caller: all three derive everything from auth.uid(), exactly like public.conversation_operational_access. Owner: postgres.
begin;
create schema cpu02_qa;
revoke all on schema cpu02_qa from public;
-- anon needs USAGE and EXECUTE only so that evaluating the policy for a signed-out request yields "no rows" instead of "permission denied"
-- (the same reason public.conversation_operational_access is granted to anon). Both functions answer nothing to anon.
grant usage on schema cpu02_qa to anon, authenticated;

-- The caller's own account and how the policy must treat them, once per statement (used inside uncorrelated sub-selects).
-- NULL / 'none' for anyone who is not a member of an account (signed out, no profile), and for an operational area without access.
create function cpu02_qa.caller_account()
returns uuid
language sql stable security definer
set search_path = public, pg_temp
as $$
  select p.account_id from public.profiles p where p.user_id = auth.uid() and p.account_role is not null limit 1
$$;

-- 'all'   : every conversation of the caller's account (flag OFF, or supervisor);
-- 'stage' : commercial / logistics, decided per conversation by stage_visible;
-- 'none'  : no access.
create function cpu02_qa.caller_mode()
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
create function cpu02_qa.stage_visible(p_account_id uuid, p_conversation_id uuid)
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

revoke all on function cpu02_qa.caller_account() from public;
revoke all on function cpu02_qa.caller_mode() from public;
revoke all on function cpu02_qa.stage_visible(uuid, uuid) from public;
grant execute on function cpu02_qa.caller_account() to anon, authenticated;
grant execute on function cpu02_qa.caller_mode() to anon, authenticated;
grant execute on function cpu02_qa.stage_visible(uuid, uuid) to anon, authenticated;
commit;
