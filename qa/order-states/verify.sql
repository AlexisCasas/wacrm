-- RLS + read-model assertions with the caller's identity. Any failure raises and stops psql.
\set ON_ERROR_STOP on
begin;
do $$
declare u record; diag record; sample record; layer record; identity_layer record; sample_layer record; n int; bad int; st text; fin text; a uuid := (select a from qa.ids); b uuid := (select b from qa.ids); c uuid := (select c from qa.ids);
  seen_orders int; seen_plain int; seen_own int; total int; want_orders int; want_plain int; want_own int;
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
    -- REGRESSION, conversation routing (conversations_select = membership AND conversation_operational_access): who sees which chats, under RLS with the
    -- caller's identity. Written from the access rules, not computed with the functions under test:
    --   chats WITH an order are in the logistics stage  -> Logistica and Supervisor only;
    --   chats WITHOUT an order are in the commercial stage -> Comercial and Supervisor only;
    --   no area (owner, viewer, sin area), another account, or the flag-off account -> nothing of account A.
    select count(*) into total from qa.expected_conversation;
    select count(*) into seen_orders from public.conversations v join qa.expected_conversation e on e.conversation_id = v.id;
    select count(*) into seen_plain from public.conversations v where v.account_id = a and v.last_message_text like 'Mensaje sintético QA sin pedido%';
    select count(*) into seen_own from public.conversations v where v.last_message_text in ('Mensaje sintético QA otra cuenta', 'Mensaje sintético QA flag apagado');
    want_orders := case when u.who in ('logistica', 'supervisor') then total else 0 end;
    want_plain := case when u.who in ('supervisor', 'comercial') then 10 else 0 end;
    want_own := case when u.who in ('otracuenta', 'flagoff') then 1 else 0 end;
    raise notice 'QA_ROUTING role=% chats_with_order=%/% chats_without_order=%/% own_account_chat=%/%',
      u.who, seen_orders, want_orders, seen_plain, want_plain, seen_own, want_own;
    if seen_orders <> want_orders or seen_plain <> want_plain or seen_own <> want_own then
      raise exception '%: routing visibility differs (chats with order % of %, without order % of %, own account % of %)',
        u.who, seen_orders, want_orders, seen_plain, want_plain, seen_own, want_own;
    end if;
    select count(*) into n from public.inbox_conversation_order_states(a);
    if u.who in ('logistica', 'supervisor') then
      -- Layered read-only diagnostic under the SAME authenticated/RLS context as the failing RPC.
      -- Print only counts and boolean checks: no UUIDs, credentials or customer data.
      select count(*) filter (where c.id is not null) as visible_expected_conversations,
             count(distinct o.id) as visible_linked_orders,
             count(distinct o.id) filter (where o.contact_id = c.contact_id) as linked_orders_matching_contact
        into layer
        from qa.expected_conversation e
        left join public.conversations c on c.id = e.conversation_id
        left join public.order_confirmations o on o.conversation_id = e.conversation_id and o.account_id = a;
      raise notice 'QA_LAYER role=% member=% logistics_access=% visible_conversations=% visible_orders=% expected_conversations_visible=% linked_orders=% linked_contact_matches=% rpc_rows=%',
        u.who, public.is_account_member(a), public.order_logistics_access(a),
        (select count(*) from public.conversations where account_id = a),
        (select count(*) from public.order_confirmations where account_id = a),
        layer.visible_expected_conversations, layer.visible_linked_orders, layer.linked_orders_matching_contact, n;
      select p.account_id = a as account_matches, p.account_role::text as account_role,
             p.operational_role::text as operational_role
        into identity_layer
        from public.profiles p where p.user_id = u.id;
      select public.conversation_operational_access(a, e.conversation_id) as stage_allowed,
             exists (select 1 from public.conversations c where c.id = e.conversation_id) as conversation_visible,
             exists (select 1 from public.order_confirmations o where o.conversation_id = e.conversation_id) as order_visible
        into sample_layer
        from qa.expected_conversation e where e.name = 'QA 001';
      raise notice 'QA_LAYER_PROFILE role=% profile_found=% account_matches=% account_role=% operational_role=% sample_stage_allowed=% sample_conversation_visible=% sample_order_visible=%',
        u.who, identity_layer is not null, identity_layer.account_matches,
        identity_layer.account_role, identity_layer.operational_role, sample_layer.stage_allowed,
        sample_layer.conversation_visible, sample_layer.order_visible;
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
    -- Account B (own order, tenant isolation). Its user must read ITS in-transit order through the same read model the API uses (needs the shipment
    -- row, hence the Shalom setting of B); nobody outside B reads anything of B.
    if u.who = 'otracuenta' then
      select count(*) into n from public.confirmed_orders_by_ui_status(b, 'in_transit');
      select count(*) into bad from public.order_shipments where account_id = b;
      raise notice 'QA_ACCOUNT_B role=% orders_visible=% shipments_visible=% in_transit_rows=%',
        u.who, (select count(*) from public.order_confirmations where account_id = b), bad, n;
      if n <> 1 or bad <> 1 then raise exception '%: expected 1 in-transit order and 1 visible shipment in its own account, got % and %', u.who, n, bad; end if;
    else
      select count(*) into n from public.order_confirmations where account_id = b;
      select count(*) into bad from public.order_shipments where account_id = b;
      if n <> 0 or bad <> 0 then raise exception '%: sees % orders and % shipments of account B', u.who, n, bad; end if;
    end if;
    select count(*) into n from public.inbox_conversation_order_states(c);
    if n <> 0 then raise exception '%: % rows of the flag-off account', u.who, n; end if;
    raise notice 'RLS PASS %', u.who;
    perform set_config('role', 'none', true);
  end loop;
end $$;
rollback;
