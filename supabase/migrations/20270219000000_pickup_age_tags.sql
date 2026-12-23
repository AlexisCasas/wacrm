-- ============================================================
-- 20270219000000_pickup_age_tags
--
-- System contact tags for Shalom orders that are still En destino:
--   day 20..29 after arrival -> "Ofertar"   (tags.system_key = 'pickup_offer')
--   day 30+                  -> "Abandono"  (tags.system_key = 'pickup_abandon'; replaces "Ofertar" for that order)
-- Day 0 is the Lima calendar day of the FIRST reliable arrival of the current guide, as decided by shalom_no_pickup_evaluate (F3-02A).
--
-- ADDITIVE and OFF BY DEFAULT: no account has a row in pickup_age_tag_settings. It never changes an order, shipment, payment, message, conversation,
-- assignment or visibility. order_pickup_age_tags (per ORDER) is the source of truth; contact_tags is its projection (union per contact).
-- ============================================================
begin;

alter table public.tags add column if not exists system_key text;
alter table public.tags drop constraint if exists tags_system_key_check;
alter table public.tags add constraint tags_system_key_check check (system_key is null or system_key in ('pickup_offer', 'pickup_abandon'));
create unique index if not exists tags_account_system_key_unique on public.tags (account_id, system_key) where system_key is not null;

create table if not exists public.pickup_age_tag_settings (
  account_id uuid primary key references public.accounts(id) on delete cascade,
  enabled boolean not null default false,
  updated_at timestamptz not null default now()
);

create table if not exists public.order_pickup_age_tags (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.accounts(id) on delete cascade,
  order_id uuid not null,
  contact_id uuid not null,
  system_key text not null check (system_key in ('pickup_offer', 'pickup_abandon')),
  arrival_date date not null,
  guide_hash text not null,
  applied_at timestamptz not null default clock_timestamp(),
  removed_at timestamptz,
  removed_reason text,
  constraint order_pickup_age_tags_order_fk foreign key (order_id, account_id)
    references public.order_confirmations (id, account_id) on delete cascade,
  constraint order_pickup_age_tags_contact_fk foreign key (contact_id, account_id)
    references public.contacts (id, account_id) on delete cascade,
  constraint order_pickup_age_tags_removed_shape check ((removed_at is null) = (removed_reason is null))
);
create unique index if not exists order_pickup_age_tags_one_active on public.order_pickup_age_tags (account_id, order_id) where removed_at is null;
create index if not exists order_pickup_age_tags_contact on public.order_pickup_age_tags (account_id, contact_id, system_key) where removed_at is null;

alter table public.pickup_age_tag_settings enable row level security;
alter table public.order_pickup_age_tags enable row level security;
revoke all on public.pickup_age_tag_settings, public.order_pickup_age_tags from public, anon, authenticated, service_role;
grant select on public.pickup_age_tag_settings, public.order_pickup_age_tags to authenticated, service_role;
grant insert, update on public.pickup_age_tag_settings to service_role;

drop policy if exists pickup_age_tag_settings_select on public.pickup_age_tag_settings;
create policy pickup_age_tag_settings_select on public.pickup_age_tag_settings
  for select to authenticated using (public.is_account_member(account_id));
drop policy if exists order_pickup_age_tags_select on public.order_pickup_age_tags;
create policy order_pickup_age_tags_select on public.order_pickup_age_tags
  for select to authenticated using (public.order_logistics_access(account_id));

-- ---------------------------------------------------------------
-- Guards. Only reconcile_pickup_age_tags() writes system tags and their links. Any other writer (browser, API, import, flow, automation,
-- bulk action) is SKIPPED, not failed: a flow or a bulk operation that happens to include one of these tags keeps working.
-- Cascades (contact, tag, user or account being deleted) are always let through.
-- ---------------------------------------------------------------
create or replace function public.pickup_tags_guard_links() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_tag uuid; v_contact uuid;
begin
  if coalesce(current_setting('wacrm.pickup_tags_writer', true), '') = 'on' then
    return case when tg_op = 'DELETE' then old else new end;
  end if;
  if tg_op = 'DELETE' then v_tag := old.tag_id; v_contact := old.contact_id; else v_tag := new.tag_id; v_contact := new.contact_id; end if;
  if exists (select 1 from public.tags t where t.id = v_tag and t.system_key is not null)
     and (tg_op <> 'DELETE' or exists (select 1 from public.contacts c where c.id = v_contact)) then
    return null;
  end if;
  -- an UPDATE must not turn a system link into an ordinary one either
  if tg_op = 'UPDATE' and exists (select 1 from public.tags t where t.id = old.tag_id and t.system_key is not null) then
    return null;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$$;
alter function public.pickup_tags_guard_links() owner to postgres;
revoke all on function public.pickup_tags_guard_links() from public, anon, authenticated, service_role;
drop trigger if exists pickup_tags_guard_links on public.contact_tags;
create trigger pickup_tags_guard_links before insert or update or delete on public.contact_tags
  for each row execute function public.pickup_tags_guard_links();

create or replace function public.pickup_tags_guard_tags() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(current_setting('wacrm.pickup_tags_writer', true), '') = 'on' then
    return case when tg_op = 'DELETE' then old else new end;
  end if;
  if tg_op = 'INSERT' then
    new.system_key := null;
    return new;
  end if;
  if tg_op = 'UPDATE' then
    -- name and color stay editable; what makes it a system tag does not
    new.system_key := old.system_key;
    if old.system_key is not null then
      new.is_order_product := false;
      new.account_id := old.account_id;
    end if;
    return new;
  end if;
  if old.system_key is not null
     and exists (select 1 from public.accounts a where a.id = old.account_id)
     and exists (select 1 from auth.users u where u.id = old.user_id) then
    return null;
  end if;
  return old;
end;
$$;
alter function public.pickup_tags_guard_tags() owner to postgres;
revoke all on function public.pickup_tags_guard_tags() from public, anon, authenticated, service_role;
drop trigger if exists pickup_tags_guard_tags on public.tags;
create trigger pickup_tags_guard_tags before insert or update or delete on public.tags
  for each row execute function public.pickup_tags_guard_tags();

-- ---------------------------------------------------------------
-- What should be true now. One row per order that is, or should become, tagged.
--   remove_reason not null -> the current row is closed.
--   target_key            -> the tag the order must carry afterwards (null = none).
-- A transient condition (Shalom error, stale query, tracking needing attention) neither adds nor removes.
-- ---------------------------------------------------------------
create or replace function public.pickup_age_tags_plan(p_account uuid, p_now timestamptz default now(), p_assume_enabled boolean default false)
returns table (order_id uuid, current_id uuid, current_key text, target_key text, contact_id uuid, arrival_date date, guide_hash text, remove_reason text)
language sql stable security definer set search_path = public as $$
  with cfg as (
    select (p_assume_enabled or coalesce((select s.enabled from public.pickup_age_tag_settings s where s.account_id = p_account), false))
       and coalesce((select o.logistics_mvp_enabled from public.order_integration_settings o where o.account_id = p_account), false)
       and coalesce((select t.shalom_tracking_enabled from public.order_shipment_settings t where t.account_id = p_account), false) as on_,
           (p_now at time zone 'America/Lima')::date as today
  ), ev as (
    select e.order_id, e.guide_hash, e.arrival_date, e.outcome
      from public.shalom_no_pickup_evaluate(p_account, 16, p_now) e
  ), cur as (
    select t.id, t.order_id, t.system_key, t.contact_id, t.arrival_date, t.guide_hash
      from public.order_pickup_age_tags t where t.account_id = p_account and t.removed_at is null
  ), j as (
    select coalesce(ev.order_id, cur.order_id) as order_id, cur.id as current_id, cur.system_key as current_key,
           cur.contact_id as current_contact, cur.arrival_date as current_arrival, cur.guide_hash as current_guide,
           ev.guide_hash, ev.arrival_date, ev.outcome, cfg.on_, cfg.today
      from ev full join cur on cur.order_id = ev.order_id cross join cfg
  ), k as (
    select j.*,
           coalesce(oc.contact_id, cv.contact_id) as contact_id,
           case
             when not j.on_ then 'disabled'
             when j.outcome is null then 'not_at_destination'
             when j.outcome in ('cancelled', 'picked_up', 'closed', 'guide_change_ambiguous', 'not_at_destination', 'delivery_ambiguous') then j.outcome
             when exists (select 1 from public.order_admin_closures a where a.account_id = p_account and a.order_id = j.order_id) then 'closed'
             when nc.management_status in ('resolved', 'in_return', 'returned') then 'case_' || nc.management_status
             when j.current_guide is not null and j.current_guide <> j.guide_hash then 'guide_changed'
           end as blocked,
           s.last_success_at
      from j
      left join public.order_confirmations oc on oc.id = j.order_id and oc.account_id = p_account
      left join public.conversations cv on cv.id = oc.conversation_id and cv.account_id = p_account
      left join public.order_shipments s on s.order_id = j.order_id and s.account_id = p_account
      left join lateral (
        select c.management_status from public.non_pickup_cases c
         where c.account_id = p_account and c.order_id = j.order_id and c.guide_hash = j.guide_hash limit 1
      ) nc on true
  ), w as (
    -- the tag the age alone would justify: only with a good answer from Shalom on or after the threshold day
    select k.*,
           case
             when k.blocked is not null or k.outcome <> 'eligible' or k.contact_id is null then null
             when k.today - k.arrival_date >= 30
                  and k.last_success_at >= ((k.arrival_date + 30)::timestamp at time zone 'America/Lima') then 'pickup_abandon'
             when k.today - k.arrival_date >= 20
                  and k.last_success_at >= ((k.arrival_date + 20)::timestamp at time zone 'America/Lima') then 'pickup_offer'
           end as wanted
      from k
  ), x as (
    select w.*,
           case
             when w.blocked is not null then null
             when w.current_key = 'pickup_abandon' or w.wanted = 'pickup_abandon' then 'pickup_abandon'
             else coalesce(w.wanted, w.current_key)
           end as target
      from w
  )
  select x.order_id, x.current_id, x.current_key, x.target,
         coalesce(x.contact_id, x.current_contact), coalesce(x.arrival_date, x.current_arrival), coalesce(x.guide_hash, x.current_guide),
         case
           when x.current_id is null then null
           when x.blocked is not null then x.blocked
           when x.target is distinct from x.current_key then 'upgraded'
           when x.contact_id is not null and x.contact_id <> x.current_contact then 'contact_changed'
         end
    from x
   where x.current_id is not null or x.target is not null
$$;
alter function public.pickup_age_tags_plan(uuid, timestamptz, boolean) owner to postgres;
revoke all on function public.pickup_age_tags_plan(uuid, timestamptz, boolean) from public, anon, authenticated;
grant execute on function public.pickup_age_tags_plan(uuid, timestamptz, boolean) to service_role;

-- ---------------------------------------------------------------
-- One account. Idempotent; serialized per account. p_dry_run writes nothing and answers as if the switch were ON (the count to review before activating).
-- With the switch off, every tag it had placed is retired.
-- ---------------------------------------------------------------
create or replace function public.reconcile_pickup_age_tags(p_account uuid, p_now timestamptz default now(), p_dry_run boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r record;
  v_applied integer := 0;
  v_removed integer := 0;
  v_key text;
  v_name text;
  v_owner uuid;
begin
  if p_account is null then raise exception 'invalid_request' using errcode = '22023'; end if;
  if not p_dry_run then perform pg_advisory_xact_lock(hashtextextended('pickup_age_tags:' || p_account::text, 0)); end if;

  if p_dry_run then
    return (
      select jsonb_build_object(
               'dry_run', true,
               'applied', count(*) filter (where p.target_key is not null and (p.current_id is null or p.remove_reason is not null)),
               'removed', count(*) filter (where p.remove_reason is not null),
               'offer', count(*) filter (where p.target_key = 'pickup_offer'),
               'abandon', count(*) filter (where p.target_key = 'pickup_abandon'))
        from public.pickup_age_tags_plan(p_account, p_now, true) p
    );
  end if;

  for r in select * from public.pickup_age_tags_plan(p_account, p_now) order by order_id loop
    if r.remove_reason is not null then
      update public.order_pickup_age_tags set removed_at = p_now, removed_reason = r.remove_reason where id = r.current_id;
      v_removed := v_removed + 1;
    end if;
    if r.target_key is not null and r.contact_id is not null and (r.current_id is null or r.remove_reason is not null) then
      insert into public.order_pickup_age_tags (account_id, order_id, contact_id, system_key, arrival_date, guide_hash, applied_at)
      values (p_account, r.order_id, r.contact_id, r.target_key, r.arrival_date, r.guide_hash, p_now);
      v_applied := v_applied + 1;
    end if;
  end loop;

  perform set_config('wacrm.pickup_tags_writer', 'on', true);

  -- the two tags are created the first time an order needs them; an existing tag with the same name is never taken over
  for v_key in
    select distinct t.system_key from public.order_pickup_age_tags t
     where t.account_id = p_account and t.removed_at is null
       and not exists (select 1 from public.tags g where g.account_id = p_account and g.system_key = t.system_key)
  loop
    v_name := case v_key when 'pickup_offer' then 'Ofertar' else 'Abandono' end;
    if exists (select 1 from public.tags g where g.account_id = p_account and lower(btrim(g.name)) = lower(v_name)) then
      v_name := v_name || ' (sistema)';
    end if;
    select a.owner_user_id into v_owner from public.accounts a where a.id = p_account;
    insert into public.tags (account_id, user_id, name, color, system_key)
    values (p_account, v_owner, v_name, case v_key when 'pickup_offer' then '#f59e0b' else '#ef4444' end, v_key);
  end loop;

  delete from public.contact_tags ct using public.tags g
   where ct.tag_id = g.id and g.account_id = p_account and g.system_key is not null
     and not exists (select 1 from public.order_pickup_age_tags t
                      where t.account_id = p_account and t.removed_at is null and t.contact_id = ct.contact_id and t.system_key = g.system_key);

  insert into public.contact_tags (contact_id, tag_id)
  select distinct t.contact_id, g.id
    from public.order_pickup_age_tags t
    join public.tags g on g.account_id = t.account_id and g.system_key = t.system_key
   where t.account_id = p_account and t.removed_at is null
  on conflict (contact_id, tag_id) do nothing;

  perform set_config('wacrm.pickup_tags_writer', '', true);
  return jsonb_build_object('dry_run', false, 'applied', v_applied, 'removed', v_removed);
end;
$$;
alter function public.reconcile_pickup_age_tags(uuid, timestamptz, boolean) owner to postgres;
revoke all on function public.reconcile_pickup_age_tags(uuid, timestamptz, boolean) from public, anon, authenticated;
grant execute on function public.reconcile_pickup_age_tags(uuid, timestamptz, boolean) to service_role;

-- Every account that has a settings row (a switched-off one is cleaned up). Called by the Shalom tick.
create or replace function public.reconcile_all_pickup_age_tags(p_now timestamptz default now())
returns jsonb
language plpgsql security definer set search_path = public as $$
declare a record; v jsonb; v_applied integer := 0; v_removed integer := 0;
begin
  for a in select s.account_id from public.pickup_age_tag_settings s order by s.account_id loop
    v := public.reconcile_pickup_age_tags(a.account_id, p_now, false);
    v_applied := v_applied + (v ->> 'applied')::integer;
    v_removed := v_removed + (v ->> 'removed')::integer;
  end loop;
  return jsonb_build_object('applied', v_applied, 'removed', v_removed);
end;
$$;
alter function public.reconcile_all_pickup_age_tags(timestamptz) owner to postgres;
revoke all on function public.reconcile_all_pickup_age_tags(timestamptz) from public, anon, authenticated;
grant execute on function public.reconcile_all_pickup_age_tags(timestamptz) to service_role;

commit;
