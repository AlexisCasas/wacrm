-- Rollback of 20270219000000_pickup_age_tags. Removes the two system tags and their links (only those: they are system-managed) and the
-- per-order history. Roll the application image back FIRST. Ordinary tags, contacts, orders and shipments are not touched.
begin;
select set_config('wacrm.pickup_tags_writer', 'on', true);

drop function if exists public.reconcile_all_pickup_age_tags(timestamptz);
drop function if exists public.reconcile_pickup_age_tags(uuid, timestamptz, boolean);
drop function if exists public.pickup_age_tags_plan(uuid, timestamptz, boolean);

delete from public.tags where system_key is not null;   -- contact_tags follow by cascade

drop trigger if exists pickup_tags_guard_links on public.contact_tags;
drop trigger if exists pickup_tags_guard_tags on public.tags;
drop function if exists public.pickup_tags_guard_links();
drop function if exists public.pickup_tags_guard_tags();
drop table if exists public.order_pickup_age_tags;
drop table if exists public.pickup_age_tag_settings;
drop index if exists public.tags_account_system_key_unique;
alter table public.tags drop constraint if exists tags_system_key_check;
alter table public.tags drop column if exists system_key;
commit;
