-- RLS + read-model assertions with the caller's identity. Any failure raises and stops psql.
\set ON_ERROR_STOP on
begin;
do $$
declare u record; diag record; sample record; n int; bad int; st text; fin text; a uuid := (select a from qa.ids); b uuid := (select b from qa.ids); c uuid := (select c from qa.ids);
begin
  if has_function_privilege('anon', 'public.inbox_conversations_by_order_state(uuid,text,text)', 'execute')
     or has_function_privilege('anon', 'public.confirmed_orders_by_ui_status(uuid,text,text)', 'execute')
     or has_function_privilege('anon', 'public.inbox_conversation_order_states(uuid,uuid[])', 'execute') then
    raise exception 'anon can execute an order-state function';
  end if;
  for u in select split_part(email, '@', 1) as who, id from auth.users where email like '%@qa.example.invalid' loop
    -- Supabase auth.uid() reads request.jwt.claim.sub on PostgreSQL.
    -- Set both the individual GUCs and the JSON claims to mirror PostgREST.
    perform set_config('request.jwt.claim.sub', u.id::text, true);
    perform set_config('request.jwt.claim.role', 'authenticated', true);
    perform set_config('request.jwt.claims', json_build_object('sub', u.id, 'role', 'authenticated')::text, true);
    perform set_config('role', 'authenticated', true);
    if auth.uid() is distinct from u.id then
      raise exception 'QA identity mismatch for %: auth.uid() does not equal seeded user', u.who;
    end if;
    if u.who in ('logistica', 'supervisor') then
      if not coalesce(public.order_logistics_access(a), false) then
        raise exception '%: logistics access denied with authenticated QA identity', u.who;
      end if;
    end if;
    select count(*) into n from public.inbox_conversation_order_states(a);
    if u.who in ('logistica', 'supervisor') then
      select count(*) into bad from qa.expected_conversation e
        left join public.inbox_conversation_order_states(a) s using (conversation_id)
       where s.ui_status is distinct from e.state or s.financial_status is distinct from e.financial;
      if bad <> 0 then
        -- Diagnostic only: preserve the failing assertion and caller's RLS context.
        -- The oracle contains synthetic QA data; never print credentials or tokens.
        select count(s.conversation_id) as matched_ids,
               count(*) filter (where s.conversation_id is null) as missing_ids,
               count(*) filter (where s.conversation_id is not null and s.ui_status is distinct from e.state) as state_diff,
               count(*) filter (where s.conversation_id is not null and s.financial_status is distinct from e.financial) as financial_diff
          into diag
          from qa.expected_conversation e
          left join public.inbox_conversation_order_states(a) s using (conversation_id);
        raise notice 'QA_DIAG role=% oracle=% rpc_rows=% matched=% missing=% state_diff=% financial_diff=%',
          u.who, (select count(*) from qa.expected_conversation), n,
          diag.matched_ids, diag.missing_ids, diag.state_diff, diag.financial_diff;
        for sample in
          select e.name, e.state as expected_state, e.financial as expected_financial,
                 s.ui_status as actual_state, s.financial_status as actual_financial
            from qa.expected_conversation e
            left join public.inbox_conversation_order_states(a) s using (conversation_id)
           where s.conversation_id is null
              or s.ui_status is distinct from e.state
              or s.financial_status is distinct from e.financial
           order by e.name
           limit 8
        loop
          raise notice 'QA_DIAG sample=% state_expected=% state_actual=% financial_expected=% financial_actual=%',
            sample.name, sample.expected_state, sample.actual_state, sample.expected_financial, sample.actual_financial;
        end loop;
        raise exception '%: % conversations differ from the oracle', u.who, bad;
      end if;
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
