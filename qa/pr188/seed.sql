-- Synthetic data only, applied BEFORE migration 20261207000000 (production-like schema). Phones use the non dialable 000 prefix.
-- qa.expected is the test oracle: state, collection and visibility are written from the intent of each case, not computed with the code under test.
\set ON_ERROR_STOP on
begin;
create schema qa;
create table qa.expected (order_id uuid primary key, customer text unique, bucket text not null, state text not null, financial text, visible boolean not null);
create function qa.uid(p text) returns uuid language sql stable as $$ select id from auth.users where email = p || '@qa.example.invalid' $$;
create function qa.account(p text) returns uuid language sql stable as $$ select account_id from public.profiles where user_id = qa.uid(p) $$;
create table qa.ids as select qa.account('owner') a, qa.account('otracuenta') b, qa.account('flagoff') c, qa.uid('owner') owner;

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

create table qa.seq (n int);
insert into qa.seq values (0);

create function qa.add(p_account uuid, p_user uuid, p_name text, p_bucket text, p_state text, p_financial text, p_at timestamptz) returns uuid language plpgsql as $$
declare v_n int; v_contact uuid; v_conv uuid; v_order uuid;
begin
  update qa.seq set n = n + 1 returning n into v_n;
  insert into public.contacts (account_id, user_id, phone, name) values (p_account, p_user, '000' || lpad(v_n::text, 8, '0'), p_name) returning id into v_contact;
  insert into public.conversations (account_id, user_id, contact_id, last_message_text, last_message_at)
  values (p_account, p_user, v_contact, 'Mensaje sintético ' || p_name, timestamptz '2026-11-01' + v_n * interval '1 minute') returning id into v_conv;
  insert into public.messages (conversation_id, sender_type, content_text) values (v_conv, 'customer', 'Mensaje sintético ' || p_name);
  insert into public.order_confirmations
    (account_id, contact_id, conversation_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
  values (p_account, v_contact, v_conv, p_at, p_name, '000' || lpad(v_n::text, 8, '0'), 'Producto QA', 1, 100, 'Destino QA', 'Vendedor QA', 'QA', 'qa-' || v_n,
    case when p_financial = 'paid' then 'acknowledged' else 'held' end) returning id into v_order;
  if p_state <> 'confirmed' then
    insert into public.order_shipments
      (order_id, account_id, tracking_number, tracking_code, created_by, logistic_status, tracking_state, last_error_kind, last_error_code, destination_episode, destination_entered_at)
    values (v_order, p_account, (90000000 + v_n)::text, 'QA' || lpad((v_n % 10000)::text, 4, '0'), p_user,
       case p_state when 'processed' then 'at_origin' when 'in_transit' then 'in_transit' when 'at_destination' then 'at_destination' when 'finalized' then 'delivered' end,
       case p_state when 'finalized' then 'delivered' when 'not_found' then 'requires_attention' else 'active' end,
       case when p_state = 'not_found' then 'order' end, case when p_state = 'not_found' then 'not_found' end,
       case when p_state = 'at_destination' then 1 else 0 end, case when p_state = 'at_destination' then least(p_at, now()) end);
  end if;
  if p_financial is not null then
    insert into public.order_financials (order_id, account_id, financial_status, paid_confirmed, paid_at)
    values (v_order, p_account, p_financial, case p_financial when 'paid' then 100 when 'partially_paid' then 40 else 0 end, case when p_financial = 'paid' then least(p_at, now()) end);
  end if;
  insert into qa.expected values (v_order, p_name, p_bucket, p_state, p_financial,
    p_bucket in ('edge', 'd30', 'future', 'abandoned-new', 'other', 'flagoff'));
  return v_order;
end $$;

do $$
declare q record; b record; s text; f text;
begin
  select * into q from qa.ids;
  -- Cutoff 2026-11-29T05:00:00Z: one second before, exactly on it (every order at the same instant: the id tie-break is exercised), the 30th and months later.
  for b in select * from (values ('old', timestamptz '2026-11-29 04:59:59+00'), ('edge', timestamptz '2026-11-29 05:00:00+00'),
                                 ('d30', timestamptz '2026-11-30 17:00:00+00'), ('future', timestamptz '2027-03-15 17:00:00+00')) t(bucket, at) loop
    foreach s in array array['confirmed','processed','in_transit','at_destination','not_found','finalized'] loop
      foreach f in array array['none','unpaid','partially_paid','paid'] loop
        perform qa.add(q.a, q.owner, 'QA ' || b.bucket || ' ' || replace(s, '_', '-') || ' ' || replace(f, '_', '-'), b.bucket, s, nullif(f, 'none'), b.at);
      end loop;
    end loop;
  end loop;
  perform qa.add(q.a, q.owner, 'QA micro', 'micro', 'confirmed', 'unpaid', timestamptz '2026-11-29 04:59:59.999999+00');
  perform qa.add(q.a, q.owner, 'QA ancient', 'ancient', 'in_transit', 'unpaid', timestamptz '2026-10-31 16:00:00+00');
  perform qa.add(q.a, q.owner, 'QA abandono viejo', 'abandoned-old', 'at_destination', 'unpaid', timestamptz '2026-11-05 12:00:00+00');
  perform qa.add(q.a, q.owner, 'QA abandono nuevo', 'abandoned-new', 'at_destination', 'unpaid', timestamptz '2026-11-29 12:00:00+00');
  -- Twin old orders for the write comparison: one is operated through the base application, the other through the candidate.
  perform qa.add(q.a, q.owner, 'QA gemelo base', 'twin', 'confirmed', 'unpaid', timestamptz '2026-11-20 12:00:00+00');
  perform qa.add(q.a, q.owner, 'QA gemelo cand', 'twin', 'confirmed', 'unpaid', timestamptz '2026-11-20 12:00:00+00');
  -- Other account (flag ON, never gets a cutoff) and flag-off account. visible = true: no cutoff ever applies to them.
  perform qa.add(q.b, qa.uid('otracuenta'), 'QA otra vieja', 'other', 'in_transit', 'unpaid', timestamptz '2026-11-01 12:00:00+00');
  perform qa.add(q.b, qa.uid('otracuenta'), 'QA otra nueva', 'other', 'confirmed', 'paid', timestamptz '2026-11-30 12:00:00+00');
  perform qa.add(q.c, qa.uid('flagoff'), 'QA flag apagado', 'flagoff', 'in_transit', 'unpaid', timestamptz '2026-11-01 12:00:00+00');
end $$;

update public.order_shipments s set destination_entered_at = now() - interval '21 days', pickup_state = 'abandoned', pickup_state_at = now(), pickup_abandoned_at = now()
  from qa.expected e where e.order_id = s.order_id and e.bucket like 'abandoned-%';

-- Logistics rows on some old and new orders (the other statuses need documents and are not seeded).
insert into public.order_logistics (order_id, account_id, status)
select e.order_id, o.account_id, 'pending_voucher' from qa.expected e join public.order_confirmations o on o.id = e.order_id
 where e.bucket in ('old', 'edge') and e.financial = 'unpaid' and o.account_id = (select a from qa.ids)
on conflict (order_id) do nothing;

select public.backfill_conversation_routing(a), public.backfill_conversation_routing(b) from qa.ids;
insert into public.order_payment_settings (account_id, order_payments_enabled) select a, true from qa.ids union all select b, true from qa.ids;
insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) select a, true from qa.ids union all select b, true from qa.ids;
commit;
analyze;
