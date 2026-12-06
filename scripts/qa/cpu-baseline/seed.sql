-- 100% synthetic, deterministic seed for the CPU baseline. Disposable CI database only (run.py refuses anything else).
-- Ids are md5 of a label; names, phones and texts are generated. Run as the local superuser.
\set ON_ERROR_STOP on

create schema qa;
create function qa.id(text) returns uuid language sql immutable as 'select md5($1)::uuid';
create function qa.u(int) returns uuid language sql immutable as $$select ('00000000-0000-4000-8000-' || lpad($1::text, 12, '0'))::uuid$$;

-- Users: the new-user trigger creates one account + profile each (normal trigger mode).
insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
select qa.u(i), '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'qa' || i || '@example.test', '', now(), '{}', '{"full_name":"QA"}', now(), now()
from generate_series(1, 11) i;

create table qa.accounts as
select 'A'::text label, account_id id, qa.u(1) owner from public.profiles where user_id = qa.u(1)
union all select 'B', account_id, qa.u(5) from public.profiles where user_id = qa.u(5)
union all select 'C', account_id, qa.u(6) from public.profiles where user_id = qa.u(6);

-- Bulk load without triggers or FK checks (CHECK, UNIQUE and NOT NULL still apply).
set session_replication_role = replica;

update public.profiles p set account_id = (select id from qa.accounts where label = x.acc), account_role = x.role::public.account_role_enum,
       operational_role = x.area::public.operational_role_enum
from (values (1,'A','owner','supervisor'), (2,'A','agent','commercial'), (3,'A','agent','logistics'), (4,'A','agent',null),
             (5,'B','owner',null), (6,'C','owner','commercial'), (7,'A','viewer','supervisor'), (8,'A','viewer','commercial'),
             (9,'A','viewer','logistics'), (10,'A','admin',null), (11,'B','agent',null)) x(i, acc, role, area)
where p.user_id = qa.u(x.i);

-- Logistics flag: ON for A and C, no settings row (OFF) for B.
insert into public.order_integration_settings (account_id, logistics_mvp_enabled) select id, true from qa.accounts where label in ('A','C')
on conflict (account_id) do update set logistics_mvp_enabled = true;
insert into public.order_payment_settings (account_id, order_payments_enabled) select id, true from qa.accounts where label in ('A','C')
on conflict (account_id) do update set order_payments_enabled = true;
insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) select id, true from qa.accounts where label = 'A'
on conflict (account_id) do update set shalom_tracking_enabled = true;

create table qa.conv as
select a.label acc, a.id account_id, a.owner, n, qa.id('conv' || a.label || n) id, qa.id('contact' || a.label || n) contact_id
from qa.accounts a join (values ('A', 36000), ('B', 11000), ('C', 300)) s(label, total) using (label) cross join lateral generate_series(1, s.total) n;
create unique index on qa.conv (acc, n);

insert into public.contacts (id, user_id, account_id, phone, name)
select contact_id, owner, account_id, '9' || lpad((n + case acc when 'A' then 0 when 'B' then 100000 else 200000 end)::text, 8, '0'), 'QA Cliente ' || acc || ' ' || n from qa.conv;
-- Contacts without a conversation.
insert into public.contacts (id, user_id, account_id, phone, name)
select qa.id('lonely' || a.label || n), a.owner, a.id, '8' || lpad((n + case a.label when 'A' then 0 else 100000 end)::text, 8, '0'), 'QA Suelto ' || a.label || ' ' || n
from qa.accounts a join (values ('A', 7000), ('B', 2000)) s(label, total) using (label) cross join lateral generate_series(1, s.total) n;

insert into public.conversations (id, user_id, account_id, contact_id, last_message_at, last_message_text, unread_count)
select id, owner, account_id, contact_id, timestamptz '2026-12-01 00:00+00' - make_interval(secs => (('x' || substr(md5(id::text), 1, 6))::bit(24)::int % 7776000)),
       case when n % 997 = 0 then 'qa zeta ' || n else 'qa mensaje ' || n end, case when n % 11 = 0 then 1 + n % 5 else 0 end
from qa.conv;

-- Routing: absence of a row means 'commercial'.
insert into public.conversation_routing (conversation_id, account_id, stage)
select id, account_id, case when n <= 1600 then 'logistics' when n <= 1660 then 'shared' else 'commercial' end from qa.conv where acc = 'A' and n <= 1740
union all select id, account_id, case when n <= 20 then 'logistics' else 'shared' end from qa.conv where acc = 'C' and n <= 25;

insert into public.tags (id, user_id, account_id, name) select qa.id('tag' || n), owner, id, 'qa-tag-' || n from qa.accounts cross join generate_series(1, 40) n where label = 'A';
insert into public.contact_tags (contact_id, tag_id) select contact_id, qa.id('tag' || (1 + n % 40)) from qa.conv where acc = 'A' and n <= 1900;

insert into public.messages (id, conversation_id, sender_type, content_text, status, created_at)
select qa.id('msg' || c.id || '-' || k), c.id, case when k % 2 = 0 then 'agent' else 'customer' end, 'qa texto ' || k, 'delivered',
       timestamptz '2026-11-01 00:00+00' + make_interval(mins => c.n % 40000 + k)
from qa.conv c cross join generate_series(1, 5) k where c.acc = 'A' or (c.acc = 'B' and c.n <= 4000) or c.acc = 'C';
insert into public.message_reactions (message_id, conversation_id, actor_type, emoji)
select qa.id('msg' || id || '-1'), id, 'customer', '+' from qa.conv where (acc = 'A' and n % 80 = 0) or (acc = 'B' and n <= 4000 and n % 200 = 0) or (acc = 'C' and n % 10 = 0);

-- QA B reactions must reference messages actually seeded (B messages exist only for n <= 4000).
-- Orders. A: 2000 with contact (orders 1901..2000 are second orders of conversations 1..100) + 20 without contact. B: 50. C: 30.
create table qa.ord as
select c.acc, c.account_id, c.owner, k, qa.id('order' || c.acc || k) id, c.id conversation_id, c.contact_id
from (select 'A' acc, k, case when k <= 1900 then k else k - 1900 end n from generate_series(1, 2000) k
      union all select 'A', k, k from generate_series(2001, 2020) k
      union all select 'B', k, k from generate_series(1, 50) k
      union all select 'C', k, k from generate_series(1, 30) k) o
join qa.conv c on c.acc = o.acc and c.n = o.n;
update qa.ord set contact_id = null where acc = 'A' and k > 2000;

insert into public.order_confirmations (id, account_id, contact_id, conversation_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
select id, account_id, contact_id, conversation_id, timestamptz '2026-11-01 00:00+00' + make_interval(mins => k), 'QA Cliente', '900000000', 'Producto sintetico', 1, 10, 'Destino QA', 'QA', 'QA', 'qa-' || acc || '-' || k, 'held' from qa.ord;

-- Logistics state by k: 0 pending_voucher, 1 voucher_validated, 2 packing, 3..5 ready_for_dispatch.
create table qa.logi as select *, case k % 6 when 0 then 'pending_voucher' when 1 then 'voucher_validated' when 2 then 'packing' else 'ready_for_dispatch' end status
from qa.ord where not (acc = 'A' and k % 20 = 19);

insert into public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by, validated_by, validated_at, version, reviewed_data)
select qa.id('voucher' || id), account_id, id, 'voucher', 'validated', 'direct', 'v-' || id, 'account-' || account_id || '/qa/v-' || id, 'qa.png', 'image/png', 1, md5(id::text) || md5('v' || id), 'upload', owner, owner, now(), 1, '{}'::jsonb
from qa.logi where status <> 'pending_voucher';
insert into public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
select qa.id('evidence' || id), account_id, id, 'evidence', 'active', 'direct', 'e-' || id, 'account-' || account_id || '/qa/e-' || id, 'qa.png', 'image/png', 1, md5('e' || id::text) || md5(id::text), 'upload', owner
from qa.logi where status = 'ready_for_dispatch';

insert into public.order_logistics (order_id, account_id, status, voucher_document_id, validated_at, packaging_started_at, packaging_completed_at, packaging_completed_by, evidence_document_id, completed_dispatch_id)
select id, account_id, status,
       case when status <> 'pending_voucher' then qa.id('voucher' || id) end, case when status <> 'pending_voucher' then now() end,
       case when status in ('packing','ready_for_dispatch') then now() end,
       case when status = 'ready_for_dispatch' then now() end, case when status = 'ready_for_dispatch' then owner end,
       case when status = 'ready_for_dispatch' then qa.id('evidence' || id) end, case when status = 'ready_for_dispatch' then qa.id('done' || id) end
from qa.logi;

insert into public.order_customer_template_dispatches (account_id, order_id, voucher_document_id, kind, conversation_id, template_name, template_language, actor_user_id, status)
select account_id, id, qa.id('voucher' || id), 'voucher', conversation_id, 'qa_template', 'es', owner, 'sent' from qa.logi where status <> 'pending_voucher' and k % 4 <> 0;

insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by, logistic_status, tracking_state, next_poll_at, last_error_kind, last_error_code, destination_episode, destination_entered_at)
select id, account_id, lpad((k + case acc when 'A' then 0 when 'B' then 10000 else 20000 end)::text, 8, '0'), 'QA' || (100 + k % 800), owner,
       s.logistic_status, s.tracking_state, case when s.tracking_state = 'active' then now() + interval '1 day' end,
       case when s.tracking_state = 'requires_attention' then 'order' end, case when s.tracking_state = 'requires_attention' then 'not_found' end,
       case when s.logistic_status = 'at_destination' then 1 else 0 end, case when s.logistic_status = 'at_destination' then now() end
from qa.logi l cross join lateral (select
       case k % 10 when 3 then 'in_transit' when 4 then 'at_destination' when 5 then 'delivered' when 9 then null else 'at_origin' end logistic_status,
       case k % 10 when 5 then 'delivered' when 9 then 'requires_attention' else 'active' end tracking_state) s
where l.status = 'ready_for_dispatch';

insert into public.order_financials (order_id, account_id, financial_status, paid_at)
select id, account_id, case k % 3 when 0 then 'unpaid' when 1 then 'partially_paid' else 'paid' end, case when k % 3 = 2 then now() end
from qa.ord where not (acc = 'A' and k % 25 = 24);

set session_replication_role = origin;
analyze;

select 'SEED ' || string_agg(t || '=' || c, ' ' order by t) from (
  select 'accounts' t, count(*) c from qa.accounts union all select 'conversations', count(*) from public.conversations
  union all select 'contacts', count(*) from public.contacts union all select 'messages', count(*) from public.messages
  union all select 'orders', count(*) from public.order_confirmations union all select 'logistics', count(*) from public.order_logistics
  union all select 'shipments', count(*) from public.order_shipments union all select 'routing', count(*) from public.conversation_routing) x;
