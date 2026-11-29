-- Synthetic data for the empty database of one QA run. Applied by up.sh after users.mjs, with -v bulk=0 (functional) or bulk=3000 (volume).
-- 48 orders = 6 states x 4 collection situations (no financial row, unpaid, partial, paid) x 2. qa.expected is the test oracle,
-- written from the intent of each case and NOT computed with the functions under test.
\set ON_ERROR_STOP on
begin;
create schema qa;
create table qa.expected (order_id uuid primary key, customer text, state text not null, financial text);
create table qa.expected_conversation (conversation_id uuid primary key, name text, state text not null, financial text);

create function qa.uid(p text) returns uuid language sql stable as $$ select id from auth.users where email = p || '@qa.example.invalid' $$;
create function qa.account(p text) returns uuid language sql stable as $$ select account_id from public.profiles where user_id = qa.uid(p) $$;
create table qa.ids as select qa.account('owner') a, qa.account('otracuenta') b, qa.account('flagoff') c, qa.uid('owner') owner;

-- Members of account A. account_id first (a trigger clears the area when the account changes), then role and area.
update public.profiles set account_id = (select a from qa.ids)
 where user_id in (qa.uid('logistica'), qa.uid('supervisor'), qa.uid('comercial'), qa.uid('viewer'), qa.uid('sinarea'));
update public.profiles set account_role = 'agent', operational_role = 'logistics'  where user_id = qa.uid('logistica');
update public.profiles set account_role = 'agent', operational_role = 'supervisor' where user_id = qa.uid('supervisor');
update public.profiles set account_role = 'agent', operational_role = 'commercial' where user_id = qa.uid('comercial');
update public.profiles set account_role = 'viewer' where user_id = qa.uid('viewer');
update public.profiles set account_role = 'agent'  where user_id = qa.uid('sinarea');
update public.profiles set operational_role = 'logistics' where user_id in (qa.uid('otracuenta'), qa.uid('flagoff'));
update public.profiles set locale = 'es' where email like '%@qa.example.invalid';

insert into public.order_integration_settings (account_id, enabled, logistics_mvp_enabled, confirm_enabled)
select a, false, true, true from qa.ids union all select b, false, true, true from qa.ids union all select c, false, false, true from qa.ids;

-- A chat with a synthetic contact. Phones use the 000 prefix, which is not a dialable number.
create function qa.chat(p_account uuid, p_user uuid, p_n int, p_name text) returns uuid language plpgsql as $$
declare v_contact uuid; v_conv uuid;
begin
  insert into public.contacts (account_id, user_id, phone, name)
  values (p_account, p_user, '000' || lpad(p_n::text, 8, '0'), p_name) returning id into v_contact;
  insert into public.conversations (account_id, user_id, contact_id, last_message_text, last_message_at)
  values (p_account, p_user, v_contact, 'Mensaje sintético ' || p_name, timestamptz '2026-11-01' + p_n * interval '1 minute') returning id into v_conv;
  insert into public.messages (conversation_id, sender_type, content_text) values (v_conv, 'customer', 'Mensaje sintético ' || p_name);
  return v_conv;
end $$;

-- p_financial NULL = no financial row. p_state 'confirmed' = no logistics information at all.
create function qa.add_order(p_conv uuid, p_n int, p_state text, p_financial text, p_at timestamptz) returns uuid language plpgsql as $$
declare c record; v_order uuid;
begin
  select v.account_id, v.user_id, v.contact_id, k.name, k.phone into c
    from public.conversations v join public.contacts k on k.id = v.contact_id where v.id = p_conv;
  insert into public.order_confirmations
    (account_id, contact_id, conversation_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name,
     confirmed_by_name, request_key, delivery_status)
  values (c.account_id, c.contact_id, p_conv, p_at, c.name, c.phone, 'Producto QA', 1, 100, 'Destino QA', 'Vendedor QA',
     'QA', 'qa-' || p_n, 'held') returning id into v_order;
  if p_state <> 'confirmed' then
    insert into public.order_shipments
      (order_id, account_id, tracking_number, tracking_code, created_by, logistic_status, tracking_state,
       last_error_kind, last_error_code, destination_episode, destination_entered_at)
    values (v_order, c.account_id, (90000000 + p_n)::text, 'QA' || lpad((p_n % 10000)::text, 4, '0'), c.user_id,
       case p_state when 'processed' then 'at_origin' when 'in_transit' then 'in_transit'
                    when 'at_destination' then 'at_destination' when 'finalized' then 'delivered' end,
       case p_state when 'finalized' then 'delivered' when 'not_found' then 'requires_attention' else 'active' end,
       case when p_state = 'not_found' then 'order' end,
       case when p_state = 'not_found' then 'not_found' end,
       case when p_state = 'at_destination' then 1 else 0 end,
       case when p_state = 'at_destination' then p_at end);
  end if;
  if p_financial is not null then
    insert into public.order_financials (order_id, account_id, financial_status, paid_confirmed, paid_at)
    values (v_order, c.account_id, p_financial,
            case p_financial when 'paid' then 100 when 'partially_paid' then 40 else 0 end,
            case when p_financial = 'paid' then p_at end);
  end if;
  insert into qa.expected values (v_order, c.name, p_state, p_financial);
  return v_order;
end $$;

-- 48 single-order chats.
do $$
declare i int; v_conv uuid; v_state text; v_fin text; q record;
begin
  select * into q from qa.ids;
  for i in 0..47 loop
    v_state := (array['confirmed','processed','in_transit','at_destination','not_found','finalized'])[i % 6 + 1];
    v_fin := (array[null,'unpaid','partially_paid','paid'])[(i / 6) % 4 + 1];
    v_conv := qa.chat(q.a, q.owner, i + 1, 'QA ' || lpad((i + 1)::text, 3, '0'));
    perform qa.add_order(v_conv, i + 1, v_state, v_fin, timestamptz '2026-11-02' + i * interval '1 hour');
    insert into qa.expected_conversation values (v_conv, 'QA ' || lpad((i + 1)::text, 3, '0'), v_state, v_fin);
  end loop;

  -- Chats without any order.
  for i in 101..110 loop perform qa.chat(q.a, q.owner, i, 'QA sin pedido ' || i); end loop;

  -- Several orders: an open one beats a newer finalized one.
  v_conv := qa.chat(q.a, q.owner, 201, 'QA multi abierto');
  perform qa.add_order(v_conv, 201, 'in_transit', 'unpaid', timestamptz '2026-11-05');
  perform qa.add_order(v_conv, 202, 'finalized', 'paid', timestamptz '2026-11-10');
  insert into qa.expected_conversation values (v_conv, 'QA multi abierto', 'in_transit', 'unpaid');
  -- Several open orders: the newest wins, and state + collection come from that same order.
  v_conv := qa.chat(q.a, q.owner, 203, 'QA multi reciente');
  perform qa.add_order(v_conv, 203, 'processed', 'paid', timestamptz '2026-11-05');
  perform qa.add_order(v_conv, 204, 'at_destination', 'partially_paid', timestamptz '2026-11-11');
  insert into qa.expected_conversation values (v_conv, 'QA multi reciente', 'at_destination', 'partially_paid');

  -- Abandoned at destination (21 days).
  v_conv := qa.chat(q.a, q.owner, 205, 'QA abandono');
  perform qa.add_order(v_conv, 205, 'at_destination', 'unpaid', now() - interval '25 days');
  update public.order_shipments set destination_entered_at = now() - interval '21 days', pickup_state = 'abandoned',
         pickup_state_at = now(), pickup_abandoned_at = now()
   where tracking_number = (90000000 + 205)::text;
  insert into qa.expected_conversation values (v_conv, 'QA abandono', 'at_destination', 'unpaid');

  -- Other account and flag-off account: one order each, to prove isolation.
  v_conv := qa.chat(q.b, qa.uid('otracuenta'), 301, 'QA otra cuenta');
  perform qa.add_order(v_conv, 301, 'in_transit', 'unpaid', now());
  v_conv := qa.chat(q.c, qa.uid('flagoff'), 302, 'QA flag apagado');
  perform qa.add_order(v_conv, 302, 'in_transit', 'unpaid', now());
end $$;

-- Volume (bulk > 0): older than everything above, so these chats fall outside the first page.

select set_config('qa.bulk', :'bulk', true);
do $$
declare i int; v_conv uuid; q record;
begin
  select * into q from qa.ids;
  if current_setting('qa.bulk')::int > 0 then
    -- The OLDEST chat of the account: only reachable beyond the first page of the Inbox.
    v_conv := qa.chat(q.a, q.owner, 400, 'QA antiguo');
    update public.conversations set last_message_at = timestamptz '2025-01-01' where id = v_conv;
    perform qa.add_order(v_conv, 400, 'in_transit', 'paid', timestamptz '2025-01-01');
    insert into qa.expected_conversation values (v_conv, 'QA antiguo', 'in_transit', 'paid');
  end if;
  for i in 1..current_setting('qa.bulk')::int loop
    v_conv := qa.chat(q.a, q.owner, 10000 + i, 'QA volumen ' || i);
    update public.conversations set last_message_at = timestamptz '2026-01-01' + i * interval '1 second' where id = v_conv;
    perform qa.add_order(v_conv, 10000 + i, (array['confirmed','processed','in_transit','at_destination','not_found','finalized'])[i % 6 + 1],
                         (array[null,'unpaid','partially_paid','paid'])[i % 4 + 1], timestamptz '2026-01-01' + i * interval '1 second');
  end loop;
end $$;

-- Conversation routing. In production the stage is written by create_order_confirmation (apply_order_confirmed_routing) in the same transaction
-- as the order. This seed inserts orders directly, so it must apply the documented step for orders that already exist: backfill_conversation_routing()
-- (idempotent, only accounts with the flag ON). Without it every chat is in the commercial stage and conversations_select hides all of them from Logistica.
-- The flag-off account is deliberately not backfilled (legacy behaviour: no routing rows).
select public.backfill_conversation_routing(a), public.backfill_conversation_routing(b) from qa.ids;

do $$
declare q record; bad int; n int;
begin
  select * into q from qa.ids;
  -- Chats with an order are in the logistics stage and chats without one have no row (= commercial), in both flag-ON accounts.
  select count(*) into bad from public.conversations v
   where v.account_id in (q.a, q.b)
     and (exists (select 1 from public.order_confirmations o where o.conversation_id = v.id))
         is distinct from
         (exists (select 1 from public.conversation_routing r where r.conversation_id = v.id and r.stage = 'logistics'));
  if bad <> 0 then raise exception 'seed: % chats have a routing stage that does not match their orders', bad; end if;
  select count(*) into n from public.conversation_routing where account_id = q.c;
  if n <> 0 then raise exception 'seed: the flag-off account has % routing rows', n; end if;
  select count(*) into n from public.conversation_routing where account_id = q.a;
  if n <> (select count(distinct o.conversation_id) from public.order_confirmations o where o.account_id = q.a) then
    raise exception 'seed: routing rows of account A (%) differ from its chats with orders', n;
  end if;
end $$;

-- Enabled AFTER the orders: no trigger back-fills a financial row on the "without financial row" cases.
insert into public.order_payment_settings (account_id, order_payments_enabled) select a, true from qa.ids;
-- Shalom tracking is enabled in BOTH flag-ON accounts: order_shipments is readable only with it (order_shipments_access), and without the shipment
-- row the state of an order falls back to "confirmed". The flag-off account stays unconfigured on purpose.
insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) select a, true from qa.ids union all select b, true from qa.ids;

grant usage on schema qa to authenticated;
grant select on all tables in schema qa to authenticated;
commit;
analyze;
