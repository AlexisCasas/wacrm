begin;
set local lock_timeout = '2s';
set local statement_timeout = '30s';
alter policy conversations_select on public.conversations to public
  using (public.is_account_member(account_id) and public.conversation_operational_access(account_id,id));
drop function internal_rls.conv_ids_routed(text[]);
drop function internal_rls.conv_accounts(text);
drop schema internal_rls;
commit;
