-- CPU-01 EXPERIMENT ONLY. Install in disposable QA after base fingerprint verification and seed.
-- Compare with public.inbox_conversation_order_states; never install outside QA.
-- The body is the EFFECTIVE definition (20261207000002_processed_requires_voucher_notice.sql, which superseded 20261206000002) plus the
-- blocks between the cpu01+ / cpu01- markers. run.py fails if the body without those blocks differs from the installed public function.
begin;
create schema cpu01_qa;
create or replace function cpu01_qa.inbox_conversation_order_states(p_account_id uuid, p_conversation_ids uuid[] default null)
returns table (conversation_id uuid, ui_status text, financial_status text)
language sql
stable
as $$
  select distinct on (x0.conversation_id) x0.conversation_id, st.ui_status, st.financial_status
    from (
      -- Orders with a contact: conversation = the (account_id, contact_id) one. LATERAL + OFFSET 0 keeps it an index lookup per ORDER: a plain
      -- join lets the planner hash the whole conversations table and run the row-level policy on every conversation of the account (about a second on a large account).
      select c.id as conversation_id, oc.id as order_id, oc.confirmed_at, oc.account_id, oc.contact_id
        from public.order_confirmations oc
        cross join lateral (
          select c0.id
            from public.conversations c0
           where c0.account_id = oc.account_id
             and c0.contact_id = oc.contact_id
           offset 0
        ) c
       where oc.account_id = p_account_id and oc.contact_id is not null
         /* cpu01+ */
         and (p_conversation_ids is null or oc.contact_id in (
           select request_c.contact_id from public.conversations request_c
            where request_c.account_id = p_account_id and request_c.id = any(p_conversation_ids)
         ))
         /* cpu01- */
      union all
      -- Orders without a contact (exceptional): the conversation recorded on the order, when the caller can see it.
      select c.id, oc.id, oc.confirmed_at, oc.account_id, oc.contact_id
        from public.order_confirmations oc
        join public.conversations c on c.id = oc.conversation_id and c.account_id = oc.account_id
       where oc.account_id = p_account_id and oc.contact_id is null
         /* cpu01+ */
         and (p_conversation_ids is null or oc.conversation_id = any(p_conversation_ids))
         /* cpu01- */
    ) x0
    cross join lateral (
      select public.order_ui_status(public.order_state_logistics(o.account_id, o.id, l.status), s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) as ui_status,
             f.financial_status
        from public.order_confirmations o
        left join public.order_logistics l on l.order_id = o.id
        left join public.order_shipments s on s.order_id = o.id
        left join public.order_financials f on f.order_id = o.id
       where o.id = x0.order_id
    ) st
   where public.order_logistics_access(p_account_id)
     and (p_conversation_ids is null or x0.conversation_id = any (p_conversation_ids))
   order by x0.conversation_id, (st.ui_status = 'finalized'), x0.confirmed_at desc, x0.order_id desc
$$;
revoke all on schema cpu01_qa from public;
grant usage on schema cpu01_qa to authenticated;
revoke all on function cpu01_qa.inbox_conversation_order_states(uuid,uuid[]) from public, anon;
grant execute on function cpu01_qa.inbox_conversation_order_states(uuid,uuid[]) to authenticated;
commit;
