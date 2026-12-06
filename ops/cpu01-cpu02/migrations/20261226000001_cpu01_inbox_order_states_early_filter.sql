-- CPU-01: early filter of public.inbox_conversation_order_states (effective definition 20261207000002 + two marked filters).
-- Expected installed body md5 (whitespace-normalised prosrc): 09c73b37c9e537deb6372163195d039a. Result md5 after this migration: 2b200f4dfd6a8d519318c6cb021a9147.
-- Rollback: ops/cpu01-cpu02/rollback/20261226000001_cpu01_rollback.sql (restores the exact previous body).
-- Run as the owner (postgres). Changes ONLY the body of public.inbox_conversation_order_states(uuid,uuid[]): signature, language, volatility,
-- SECURITY INVOKER, owner and ACL are preserved by CREATE OR REPLACE and re-checked by the guard. Nothing else is touched.
begin;
set local lock_timeout = '2s';
set local statement_timeout = '30s';
do $guard$
declare
  v_md5 text;
  v_attrs text;
begin
  select md5(btrim(regexp_replace(p.prosrc, '\s+', ' ', 'g'))),
         concat_ws('|', l.lanname, p.prosecdef, p.provolatile, p.proisstrict, pg_get_function_arguments(p.oid), pg_get_function_result(p.oid),
                   coalesce(array_to_string(p.proconfig, ','), ''), pg_get_userbyid(p.proowner))
    into v_md5, v_attrs
    from pg_proc p join pg_language l on l.oid = p.prolang
   where p.oid = to_regprocedure('public.inbox_conversation_order_states(uuid,uuid[])');
  if v_md5 is null then raise exception 'CPU-01 guard: public.inbox_conversation_order_states(uuid,uuid[]) does not exist'; end if;
  if v_attrs <> 'sql|f|s|f|p_account_id uuid, p_conversation_ids uuid[] DEFAULT NULL::uuid[]|TABLE(conversation_id uuid, ui_status text, financial_status text)||postgres' then
    raise exception 'CPU-01 guard: unexpected attributes: %', v_attrs;
  end if;
  if v_md5 = '2b200f4dfd6a8d519318c6cb021a9147' then
    raise notice 'CPU-01 guard: already applied; re-applying the same body';
  elsif v_md5 <> '09c73b37c9e537deb6372163195d039a' then
    raise exception 'CPU-01 guard: installed body (md5 %) is neither the expected one nor the target; refusing to overwrite', v_md5;
  end if;
  if to_regprocedure('public.order_ui_status(text,text,text,text,text)') is null or to_regprocedure('public.order_state_logistics(uuid,uuid,text)') is null
     or to_regprocedure('public.order_logistics_access(uuid)') is null then
    raise exception 'CPU-01 guard: a dependency of the function is missing';
  end if;
end
$guard$;
CREATE OR REPLACE FUNCTION public.inbox_conversation_order_states(p_account_id uuid, p_conversation_ids uuid[] DEFAULT NULL::uuid[])
 RETURNS TABLE(conversation_id uuid, ui_status text, financial_status text)
 LANGUAGE sql
 STABLE
AS $function$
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
$function$;
commit;
