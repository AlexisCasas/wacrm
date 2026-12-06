-- CPU-02 QA ONLY: inspect account-constant caller context without modifying production RLS.
-- Install ONLY after base parity/matrix and CPU-01 equivalence, on disposable CI PostgreSQL.
begin;
create schema cpu02_qa;
revoke all on schema cpu02_qa from public;
grant usage on schema cpu02_qa to authenticated;
create function cpu02_qa.caller_context()
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'account_id', p.account_id,
    'operational_role', p.operational_role,
    'logistics_enabled', coalesce(s.logistics_mvp_enabled, false)
  )
  from public.profiles p
  left join public.order_integration_settings s on s.account_id=p.account_id
  where p.user_id = auth.uid()
  limit 1
$$;
revoke all on function cpu02_qa.caller_context() from public, anon;
grant execute on function cpu02_qa.caller_context() to authenticated;
commit;
