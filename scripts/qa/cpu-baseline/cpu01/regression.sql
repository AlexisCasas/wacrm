-- CPU-01 regressions: 100% synthetic, DISPOSABLE database only. Loaded AFTER the baseline measurements, so the shared seed and its
-- metrics stay unchanged. qa.reg_expected is the hand-written answer a supervisor of account A must get from BOTH functions.
\set ON_ERROR_STOP on
set session_replication_role = replica;

create table qa.reg (s text primary key, stage text not null default 'shared');
insert into qa.reg (s) values ('no_notice'), ('notice_sent'), ('notice_claimed'), ('notice_sending'), ('notice_failed'), ('notice_uncertain'),
 ('message_failed'), ('summary_only'), ('old_voucher'), ('packing_no_notice'), ('at_origin_no_notice'), ('in_transit'), ('at_destination'),
 ('not_found'), ('only_finalized'), ('finalized_is_newer'), ('two_open'), ('same_instant'), ('bare_order'), ('contactless_newer'),
 ('contactless_only'), ('by_contact'), ('recorded_elsewhere'), ('hidden_from_logistics'), ('logistics_stage'), ('no_orders');
update qa.reg set stage = 'commercial' where s = 'hidden_from_logistics';
update qa.reg set stage = 'logistics' where s = 'logistics_stage';

insert into public.contacts (id, user_id, account_id, phone, name)
select qa.id('regcontact' || s), a.owner, a.id, '7' || lpad(row_number() over (order by s)::text, 8, '0'), 'QA Regresion ' || s from qa.reg, qa.accounts a where a.label = 'A';
insert into public.conversations (id, user_id, account_id, contact_id, last_message_at, last_message_text, unread_count)
select qa.id('regconv' || s), a.owner, a.id, qa.id('regcontact' || s), timestamptz '2026-12-02 00:00+00', 'qa regresion', 0 from qa.reg, qa.accounts a where a.label = 'A';
insert into public.conversation_routing (conversation_id, account_id, stage)
select qa.id('regconv' || s), a.id, stage from qa.reg, qa.accounts a where a.label = 'A';

-- rank: tie-breaker encoded in the order id (higher rank = higher id). link: 'contact', 'none' (order without contact), 'elsewhere'
-- (contact of this conversation, but the order records the conversation 'recorded_elsewhere').
create table qa.reg_ord (s text, rank int, minute int, link text, logistics text, notice text, shipment text, financial text);
insert into qa.reg_ord values
 ('no_notice',1,1,'contact','voucher_validated',null,null,'partially_paid'),
 ('notice_sent',1,1,'contact','voucher_validated','sent',null,'paid'),
 ('notice_claimed',1,1,'contact','voucher_validated','claimed',null,'unpaid'),
 ('notice_sending',1,1,'contact','voucher_validated','sending',null,'unpaid'),
 ('notice_failed',1,1,'contact','voucher_validated','failed',null,'unpaid'),
 ('notice_uncertain',1,1,'contact','voucher_validated','uncertain',null,'unpaid'),
 ('message_failed',1,1,'contact','voucher_validated','sent_message_failed',null,'paid'),
 ('summary_only',1,1,'contact','voucher_validated','summary',null,'paid'),
 ('old_voucher',1,1,'contact','voucher_validated','old_voucher',null,'paid'),
 ('packing_no_notice',1,1,'contact','packing',null,null,'partially_paid'),
 ('at_origin_no_notice',1,1,'contact','voucher_validated',null,'at_origin','paid'),
 ('in_transit',1,1,'contact','voucher_validated',null,'in_transit','paid'),
 ('at_destination',1,1,'contact','voucher_validated',null,'at_destination','paid'),
 ('not_found',1,1,'contact','voucher_validated',null,'not_found','paid'),
 ('only_finalized',1,1,'contact','voucher_validated','sent','delivered','unpaid'),
 ('only_finalized',2,2,'contact','voucher_validated','sent','delivered','paid'),
 ('finalized_is_newer',1,1,'contact','pending_voucher',null,null,'unpaid'),
 ('finalized_is_newer',2,2,'contact','voucher_validated','sent','delivered','paid'),
 ('two_open',1,1,'contact','voucher_validated',null,'in_transit','paid'),
 ('two_open',2,2,'contact','voucher_validated',null,null,'unpaid'),
 ('same_instant',1,5,'contact','voucher_validated',null,'in_transit','paid'),
 ('same_instant',2,5,'contact','voucher_validated',null,'at_destination','partially_paid'),
 ('bare_order',1,1,'contact',null,null,null,null),
 ('contactless_newer',1,1,'contact','pending_voucher',null,null,'unpaid'),
 ('contactless_newer',2,2,'none','voucher_validated',null,'in_transit','paid'),
 ('contactless_only',1,1,'none','voucher_validated',null,'in_transit','partially_paid'),
 ('by_contact',1,1,'elsewhere','pending_voucher',null,null,'unpaid'),
 ('hidden_from_logistics',1,1,'contact','pending_voucher',null,null,'unpaid'),
 ('logistics_stage',1,1,'contact','voucher_validated','sent',null,'paid');

create table qa.reg_x as
select r.*, a.id account_id, a.owner, ('f0000000-0000-4000-8000-' || lpad((row_number() over (order by s, rank))::text, 12, '0'))::uuid id,
       row_number() over (order by s, rank) k
from qa.reg_ord r, qa.accounts a where a.label = 'A';

insert into public.order_confirmations (id, account_id, contact_id, conversation_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
select id, account_id, case when link <> 'none' then qa.id('regcontact' || s) end, qa.id('regconv' || case when link = 'elsewhere' then 'recorded_elsewhere' else s end),
       timestamptz '2026-11-20 00:00+00' + make_interval(mins => minute), 'QA Cliente', '900000000', 'Producto sintetico', 1, 10, 'Destino QA', 'QA', 'QA', 'qa-reg-' || k, 'held' from qa.reg_x;

insert into public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by, validated_by, validated_at, version, reviewed_data)
select qa.id('regvoucher' || id || v), account_id, id, 'voucher', st, 'direct', 'rv' || v || '-' || id, 'account-' || account_id || '/qa/rv' || v || '-' || id, 'qa.png', 'image/png', 1,
       md5(v || id::text) || md5(id::text || v), 'upload', owner, owner, now(), v, '{}'::jsonb
from qa.reg_x cross join lateral (values (2, 'validated'), (1, case when notice = 'old_voucher' then 'superseded' end)) d(v, st)
where logistics in ('voucher_validated', 'packing') and st is not null;

insert into public.order_logistics (order_id, account_id, status, voucher_document_id, validated_at, packaging_started_at)
select id, account_id, logistics, case when logistics <> 'pending_voucher' then qa.id('regvoucher' || id || 2) end,
       case when logistics <> 'pending_voucher' then now() end, case when logistics = 'packing' then now() end
from qa.reg_x where logistics is not null;

insert into public.messages (id, conversation_id, sender_type, content_text, status)
select qa.id('regmsg' || id), qa.id('regconv' || s), 'agent', 'qa aviso', 'failed' from qa.reg_x where notice = 'sent_message_failed';

insert into public.order_customer_template_dispatches (account_id, order_id, voucher_document_id, kind, status, conversation_id, template_name, template_language, actor_user_id, message_row_id)
select account_id, id, qa.id('regvoucher' || id || case when notice = 'old_voucher' then 1 else 2 end), case when notice = 'summary' then 'summary' else 'voucher' end,
       case when notice in ('claimed', 'sending', 'failed', 'uncertain') then notice else 'sent' end, qa.id('regconv' || s), 'qa_template', 'es', owner,
       case when notice = 'sent_message_failed' then qa.id('regmsg' || id) end
from qa.reg_x where notice is not null;

insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by, logistic_status, tracking_state, next_poll_at, last_error_kind, last_error_code, destination_episode, destination_entered_at)
select id, account_id, (99000000 + k)::text, 'QAR', owner, case when shipment <> 'not_found' then shipment end,
       case shipment when 'delivered' then 'delivered' when 'not_found' then 'requires_attention' else 'active' end,
       case when shipment not in ('delivered', 'not_found') then now() + interval '1 day' end,
       case when shipment = 'not_found' then 'order' end, case when shipment = 'not_found' then 'not_found' end,
       case when shipment = 'at_destination' then 1 else 0 end, case when shipment = 'at_destination' then now() end
from qa.reg_x where shipment is not null;

insert into public.order_financials (order_id, account_id, financial_status, paid_at)
select id, account_id, financial, case when financial = 'paid' then now() end from qa.reg_x where financial is not null;

-- Orders of other accounts without contact that record a conversation of account A: they must never surface there.
insert into public.order_confirmations (id, account_id, contact_id, conversation_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
select qa.id('regforeign' || label), id, null, qa.id('regconv' || 'no_orders'), timestamptz '2026-11-21 00:00+00', 'QA Cliente', '900000000', 'Producto sintetico', 1, 10, 'Destino QA', 'QA', 'QA', 'qa-reg-foreign-' || label, 'held'
from qa.accounts where label in ('B', 'C');

create table qa.reg_expected (s text primary key, ui_status text not null, financial_status text);
insert into qa.reg_expected values
 ('no_notice','confirmed','partially_paid'), ('notice_sent','processed','paid'), ('notice_claimed','confirmed','unpaid'),
 ('notice_sending','confirmed','unpaid'), ('notice_failed','confirmed','unpaid'), ('notice_uncertain','confirmed','unpaid'),
 ('message_failed','confirmed','paid'), ('summary_only','confirmed','paid'), ('old_voucher','confirmed','paid'),
 ('packing_no_notice','confirmed','partially_paid'), ('at_origin_no_notice','processed','paid'), ('in_transit','in_transit','paid'),
 ('at_destination','at_destination','paid'), ('not_found','not_found','paid'), ('only_finalized','finalized','paid'),
 ('finalized_is_newer','confirmed','unpaid'), ('two_open','confirmed','unpaid'), ('same_instant','at_destination','partially_paid'),
 ('bare_order','confirmed',null), ('contactless_newer','in_transit','paid'), ('contactless_only','in_transit','partially_paid'),
 ('by_contact','confirmed','unpaid'), ('hidden_from_logistics','confirmed','unpaid'), ('logistics_stage','processed','paid');

set session_replication_role = origin;
analyze;
select 'CPU01 REGRESSION SEED scenarios=' || (select count(*) from qa.reg) || ' orders=' || (select count(*) from qa.reg_x);
