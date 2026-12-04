-- Candidate 1C (QA only, not applied anywhere): the SELECT policy of conversations evaluated per query instead of per row.
-- Same decision table as conversation_operational_access(): flag off => every member; flag on => supervisor all, commercial = not 'logistics' stage
-- (a conversation without a routing row is 'commercial'), logistics = routing stage in (logistics, shared), no operational area => nothing.
-- The helpers live in a schema that is not exposed through the API and are only executable by the authenticated role.
begin;
set local lock_timeout = '2s';
set local statement_timeout = '30s';
-- Fail closed if an unexpected schema already exists. Dedicated QA candidate.
create schema internal_rls;
revoke all on schema internal_rls from public;
grant usage on schema internal_rls to authenticated;

create function internal_rls.conv_accounts(p_mode text) returns setof uuid
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select p.account_id
  from public.profiles p
  left join public.order_integration_settings s on s.account_id = p.account_id
  where p.user_id = auth.uid()
    and p.account_role in ('owner','admin','agent','viewer')
    and case p_mode
          when 'all'        then (not coalesce(s.logistics_mvp_enabled, false)) or p.operational_role = 'supervisor'
          when 'commercial' then coalesce(s.logistics_mvp_enabled, false) and p.operational_role = 'commercial'
          when 'logistics'  then coalesce(s.logistics_mvp_enabled, false) and p.operational_role = 'logistics'
          else false
        end
$$;

create function internal_rls.conv_ids_routed(p_stages text[]) returns setof uuid
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select r.conversation_id
  from public.conversation_routing r
  where r.stage = any (p_stages)
    and r.account_id in (select internal_rls.conv_accounts('commercial') union select internal_rls.conv_accounts('logistics'))
$$;

revoke all on function internal_rls.conv_accounts(text), internal_rls.conv_ids_routed(text[]) from public;
grant execute on function internal_rls.conv_accounts(text), internal_rls.conv_ids_routed(text[]) to authenticated;

alter policy conversations_select on public.conversations to authenticated using (
  account_id in (select internal_rls.conv_accounts('all'))
  or (account_id in (select internal_rls.conv_accounts('commercial')) and id not in (select internal_rls.conv_ids_routed(array['logistics'])))
  or (account_id in (select internal_rls.conv_accounts('logistics')) and id in (select internal_rls.conv_ids_routed(array['logistics', 'shared'])))
);
commit;
