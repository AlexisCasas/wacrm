-- Post-B6 synthetic QA only: Account A 30k conversations, 1600 orders.
\set ON_ERROR_STOP on
begin;
set local statement_timeout = '15min';
create table qa.perf_rows as
select n, gen_random_uuid() as contact_id, gen_random_uuid() as conversation_id
from generate_series(1, 29939) n;
insert into public.contacts (id, account_id, user_id, phone, name)
select r.contact_id, q.a, q.owner, '000' || lpad((500000+r.n)::text,8,'0'), 'QA escala ' || r.n
from qa.perf_rows r cross join qa.ids q;
insert into public.conversations (id, account_id, user_id, contact_id, last_message_text, last_message_at)
select r.conversation_id,q.a,q.owner,r.contact_id,'Mensaje sintético QA escala ' || r.n,
       timestamptz '2026-10-01' + r.n * interval '1 second'
from qa.perf_rows r cross join qa.ids q;
insert into public.order_confirmations
(account_id,contact_id,conversation_id,confirmed_at,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
select q.a,r.contact_id,r.conversation_id,timestamptz '2026-10-01' + r.n * interval '1 second',
       'QA escala ' || r.n,'000' || lpad((500000+r.n)::text,8,'0'),'Producto QA',1,100,'Destino QA','Vendedor QA','QA','qa-scale-' || r.n,'held'
from qa.perf_rows r cross join qa.ids q where r.n <= 1547;
select public.backfill_conversation_routing(a) from qa.ids;
do $$
declare v_account uuid := (select a from qa.ids); chats int; orders int; routed int;
begin
 select count(*) into chats from public.conversations where account_id=v_account;
 select count(*) into orders from public.order_confirmations where account_id=v_account;
 select count(*) into routed from public.conversation_routing where account_id=v_account and stage='logistics';
 if chats<>30000 or orders<>1600 or routed<>1598 then
   raise exception 'QA scale mismatch: conversations %, orders %, routed %',chats,orders,routed;
 end if;
 raise notice 'QA_PERF_SEED_PASS conversations=% orders=% routed=%',chats,orders,routed;
end $$;
commit;
analyze;
