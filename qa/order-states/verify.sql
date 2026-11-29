-- RLS + read-model assertions with the caller's identity. Any failure raises and stops psql.
\set ON_ERROR_STOP on
begin;
do $$
declare u record; n int; bad int; st text; fin text; a uuid := (select a from qa.ids); b uuid := (select b from qa.ids); c uuid := (select c from qa.ids);
begin
  if has_function_privilege('anon', 'public.inbox_conversations_by_order_state(uuid,text,text)', 'execute')
     or has_function_privilege('anon', 'public.confirmed_orders_by_ui_status(uuid,text,text)', 'execute')
     or has_function_privilege('anon', 'public.inbox_conversation_order_states(uuid,uuid[])', 'execute') then
    raise exception 'anon can execute an order-state function';
  end if;
  for u in select split_part(email, '@', 1) as who, id from auth.users where email like '%@qa.example.invalid' loop
    perform set_config('request.jwt.claims', json_build_object('sub', u.id, 'role', 'authenticated')::text, true);
    perform set_config('role', 'authenticated', true);
    select count(*) into n from public.inbox_conversation_order_states(a);
    if u.who in ('logistica', 'supervisor') then
      select count(*) into bad from qa.expected_conversation e
        left join public.inbox_conversation_order_states(a) s using (conversation_id)
       where s.ui_status is distinct from e.state or s.financial_status is distinct from e.financial;
      if bad <> 0 then raise exception '%: % conversations differ from the oracle', u.who, bad; end if;
      if exists (select 1 from public.inbox_conversation_order_states(a) s join public.conversations v on v.id = s.conversation_id
                  where v.last_message_text like 'Mensaje sintético QA sin pedido%') then raise exception '%: a chat without orders has a state', u.who; end if;
      select count(*) into bad from qa.expected e
        join public.order_confirmations o on o.id = e.order_id and o.account_id = a
       where not exists (select 1 from public.confirmed_orders_by_ui_status(a, e.state) f where f.id = e.order_id);
      if bad <> 0 then raise exception '%: % orders missing from their state filter', u.who, bad; end if;
      -- Exactness of every Estado x Cobranza combination over the seeded chats (both directions).
      foreach st in array array[null,'confirmed','processed','in_transit','at_destination','not_found','finalized'] loop
        foreach fin in array array[null,'balance','unpaid','partially_paid','paid'] loop
          with want as (
            select conversation_id as id from qa.expected_conversation e
             where (st is null or e.state = st)
               and (fin is null or (fin = 'balance' and e.financial in ('unpaid','partially_paid')) or e.financial = fin)
          ), got as (
            select f.id from public.inbox_conversations_by_order_state(a, st, fin) f
             where f.id in (select conversation_id from qa.expected_conversation)
          )
          select count(*) into bad from ((select id from want except select id from got) union all (select id from got except select id from want)) d;
          if bad <> 0 then raise exception '%: filter %/% differs in % chats', u.who, st, fin, bad; end if;
        end loop;
      end loop;
    elsif n <> 0 then
      raise exception '%: expected no rows for account A, got %', u.who, n;
    end if;
    -- The other accounts: own rows only for the account with the flag ON; nothing when it is OFF.
    select count(*) into n from public.inbox_conversation_order_states(b);
    if n <> (case when u.who = 'otracuenta' then 1 else 0 end) then raise exception '%: % rows of account B', u.who, n; end if;
    select count(*) into n from public.inbox_conversation_order_states(c);
    if n <> 0 then raise exception '%: % rows of the flag-off account', u.who, n; end if;
    raise notice 'RLS PASS %', u.who;
    perform set_config('role', 'none', true);
  end loop;
end $$;
rollback;
