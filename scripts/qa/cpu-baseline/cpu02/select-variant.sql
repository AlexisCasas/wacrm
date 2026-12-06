-- CPU-02 SELECT RLS experiment only on disposable GitHub Actions QA database.
-- Applied AFTER original parity and permission matrix, never included in production migrations.
begin;
create function cpu02_qa.allowed_with_context(p_account_id uuid, p_conversation_id uuid, p_context jsonb)
returns boolean
language sql stable security definer
set search_path = public, pg_temp
as $$
 select case
   when auth.uid() is null or p_account_id is null or p_context is null then false
   -- Preserve effective access; explicit account equality also prevents cross-account reuse of caller metadata.
   when (p_context->>'account_id') is distinct from p_account_id::text then false
   when not coalesce((p_context->>'logistics_enabled')::boolean,false) then true
   when p_context->>'operational_role' = 'supervisor' then true
   when p_context->>'operational_role' = 'commercial' then
      coalesce((select coalesce(r.stage,'commercial') in ('commercial','shared')
                from (select 1) one left join public.conversation_routing r
                 on r.conversation_id=p_conversation_id and r.account_id=p_account_id),false)
   when p_context->>'operational_role' = 'logistics' then
      coalesce((select coalesce(r.stage,'commercial') in ('logistics','shared')
                from (select 1) one left join public.conversation_routing r
                 on r.conversation_id=p_conversation_id and r.account_id=p_account_id),false)
   else false
 end
$$;
revoke all on function cpu02_qa.allowed_with_context(uuid,uuid,jsonb) from public, anon;
grant execute on function cpu02_qa.allowed_with_context(uuid,uuid,jsonb) to authenticated;
-- Scope: SELECT policy on conversations only. Leave UPDATE, DELETE, messages, routing and Realtime unchanged.
alter policy conversations_select on public.conversations using (
  public.is_account_member(account_id)
  and cpu02_qa.allowed_with_context(account_id,id,(select cpu02_qa.caller_context()))
);
commit;
