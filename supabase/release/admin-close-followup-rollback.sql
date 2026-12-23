-- Rollback of 20270222000000_admin_close_followup. Roll the app back first (or leave it: it only logs that the functions are missing).
-- Resumed contacts stay resumed; the follow-up history is dropped with the table (export it first if support needs it).
begin;
drop trigger if exists order_admin_closure_queue_followup on public.order_admin_closures;
drop function if exists public.order_admin_closure_queue_followup();
drop function if exists public.claim_admin_close_followups(uuid, boolean, integer);
drop function if exists public.resume_contact_after_admin_close(uuid, uuid, uuid, uuid);
drop table if exists public.order_admin_close_followups;
drop table if exists public.order_admin_close_followup_settings;
commit;
