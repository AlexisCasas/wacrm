-- ============================================================
-- 20270222000000_admin_close_followup  (CLOSE-FOLLOWUP-01)
--
-- When an order BECOMES "Finalizado administrativamente" (a row is inserted in order_admin_closures), for accounts that switched it on:
--   1. the contact's automations paused BY THE ORDER CONFIRMATION are resumed (same effect as the "Reanudar" button);
--   2. one WhatsApp follow-up (the flow named exactly 'Ofertas Herramientas') is queued for that order. The application sends it.
-- Runs and waits that the confirmation ended stay ended: order_stop_at is kept, so nothing that was already sent or cancelled can repeat.
-- A seller's manual pause is never overridden, and nothing is resumed while the contact still has another open order.
-- Only the transition queues: closures that already exist get no row, ever (no backfill). Off by default per account.
--
-- Activate:  INSERT INTO order_admin_close_followup_settings (account_id, enabled) VALUES ('<account>', true)
--              ON CONFLICT (account_id) DO UPDATE SET enabled = true, updated_at = now();
-- Pause:     UPDATE order_admin_close_followup_settings SET enabled = false;   (queued rows are not sent while off)
-- Support:   SELECT order_id, status, reason, attempts, updated_at FROM order_admin_close_followups WHERE status <> 'sent';
-- ROLLBACK:  supabase/release/admin-close-followup-rollback.sql
-- ============================================================
-- Apply in one transaction (psql -1).
set lock_timeout = '5s';

create table if not exists public.order_admin_close_followup_settings (
  account_id uuid primary key references public.accounts(id) on delete cascade,
  enabled boolean not null default false,
  updated_at timestamptz not null default now()
);

create table if not exists public.order_admin_close_followups (
  order_id uuid primary key references public.order_admin_closures(order_id) on delete cascade,
  account_id uuid not null,
  contact_id uuid,
  conversation_id uuid,
  closed_by uuid not null,
  status text not null default 'pending' check (status in ('pending', 'sending', 'sent', 'failed', 'uncertain')),
  reason text,
  resume_result text,
  attempts integer not null default 0,
  next_attempt_at timestamptz not null default now(),
  claim_token uuid,
  claimed_at timestamptz,
  flow_id uuid,
  flow_run_id uuid,
  sent_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_order_admin_close_followups_due on public.order_admin_close_followups (next_attempt_at) where status in ('pending', 'sending');

-- Server only: the API reads them with the service role after its own authorization.
alter table public.order_admin_close_followup_settings enable row level security;
alter table public.order_admin_close_followups enable row level security;
revoke all on public.order_admin_close_followup_settings, public.order_admin_close_followups from public, anon, authenticated;
grant all on public.order_admin_close_followup_settings, public.order_admin_close_followups to service_role;

create or replace function public.resume_contact_after_admin_close(p_account uuid, p_contact uuid, p_order uuid, p_actor uuid)
returns text language plpgsql security definer set search_path = public as $$
declare s public.contact_automation_settings%rowtype;
begin
  -- The row lock "Confirmar pedido" takes: a confirmation in flight finishes first, and the next statement sees its order.
  perform 1 from contacts where id = p_contact and account_id = p_account for update;
  if not found then return 'no_contact'; end if;
  if exists (
    select 1 from order_confirmations o
     where o.account_id = p_account and o.id <> p_order
       and (o.contact_id = p_contact
            or o.conversation_id in (select v.id from conversations v where v.account_id = p_account and v.contact_id = p_contact))
       and not exists (select 1 from order_admin_closures c where c.order_id = o.id)
       and not exists (select 1 from order_cancellations c where c.order_id = o.id)
       and not exists (select 1 from confirmed_order_list_exclusions x where x.order_id = o.id and x.account_id = o.account_id)
       and not exists (select 1 from order_shipments sh where sh.order_id = o.id and (sh.logistic_status = 'delivered' or sh.tracking_state = 'delivered'))
       and not exists (select 1 from order_manual_deliveries d where d.order_id = o.id)
  ) then
    return 'other_open_order';
  end if;
  select * into s from contact_automation_settings x where x.contact_id = p_contact and x.account_id = p_account for update;
  if not found or not s.keyword_automations_paused then return 'not_paused'; end if;
  -- Only the pause the order put there (same test the send fences use). Anything changed later is a person's decision.
  if s.order_stop_at is null or s.updated_at is distinct from s.order_stop_at then return 'manual_pause'; end if;
  update contact_automation_settings set keyword_automations_paused = false, updated_at = clock_timestamp(), updated_by_user_id = p_actor
   where contact_id = p_contact;
  return 'resumed';
end;
$$;

create or replace function public.order_admin_closure_queue_followup() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_contact uuid; v_conv uuid; v_resume text;
begin
  if not exists (select 1 from order_admin_close_followup_settings s where s.account_id = new.account_id and s.enabled) then
    return new;
  end if;
  select o.contact_id, o.conversation_id into v_contact, v_conv from order_confirmations o where o.id = new.order_id and o.account_id = new.account_id;
  if v_contact is null then
    select v.contact_id into v_contact from conversations v where v.id = v_conv and v.account_id = new.account_id;
  end if;
  if v_conv is null then
    select v.id into v_conv from conversations v where v.account_id = new.account_id and v.contact_id = v_contact order by v.created_at desc limit 1;
  end if;
  v_resume := case when v_contact is null then 'no_contact'
                   else public.resume_contact_after_admin_close(new.account_id, v_contact, new.order_id, new.closed_by) end;
  insert into order_admin_close_followups (order_id, account_id, contact_id, conversation_id, closed_by, resume_result)
  values (new.order_id, new.account_id, v_contact, v_conv, new.closed_by, v_resume)
  on conflict (order_id) do nothing;
  return new;
end;
$$;
drop trigger if exists order_admin_closure_queue_followup on public.order_admin_closures;
create trigger order_admin_closure_queue_followup after insert on public.order_admin_closures
  for each row execute function public.order_admin_closure_queue_followup();

-- The only way into 'sending'. Every gate is evaluated here, under the row lock, immediately before the application sends.
--   p_order + p_manual = false : first attempt of one order (right after closing)
--   p_order + p_manual = true  : a person pressed "Reintentar" (also takes a 'failed' row)
--   p_order null               : the cron, only 'pending' rows that are due
-- 'sent' and 'uncertain' are never taken again.
create or replace function public.claim_admin_close_followups(p_order uuid default null, p_manual boolean default false, p_limit integer default 5)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  f public.order_admin_close_followups%rowtype;
  v_out jsonb := '[]'::jsonb;
  v_reason text;
  v_resume text;
  v_flow uuid;
  v_count integer;
  v_token uuid;
begin
  if p_limit is null or p_limit < 1 or p_limit > 25 or (p_manual and p_order is null) then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  -- A process that died while sending: Meta may or may not have the message, so it is never sent again automatically.
  update order_admin_close_followups set status = 'uncertain', reason = 'send_interrupted', claim_token = null, updated_at = now()
   where status = 'sending' and claimed_at < now() - interval '10 minutes';

  for f in
    select x.* from order_admin_close_followups x
     where (p_order is null or x.order_id = p_order)
       and exists (select 1 from order_admin_close_followup_settings s where s.account_id = x.account_id and s.enabled)
       and ((p_manual and x.status in ('pending', 'failed')) or (not p_manual and x.status = 'pending' and x.next_attempt_at <= now()))
     order by x.next_attempt_at
     limit p_limit
     for update skip locked
  loop
    v_reason := null; v_flow := null; v_resume := f.resume_result;
    if not p_manual and f.created_at < now() - interval '24 hours' then
      v_reason := coalesce(f.reason, 'retry_period_elapsed');
    elsif f.contact_id is null or f.conversation_id is null then
      v_reason := 'no_conversation';
    elsif exists (select 1 from order_cancellations c where c.order_id = f.order_id) then
      v_reason := 'order_cancelled';
    elsif exists (select 1 from contacts c where c.id = f.contact_id and c.blocked) then
      v_reason := 'contact_blocked';
    else
      v_resume := public.resume_contact_after_admin_close(f.account_id, f.contact_id, f.order_id, f.closed_by);
      if v_resume = 'manual_pause' then
        v_reason := 'contact_paused_manually';
      elsif v_resume in ('other_open_order', 'no_contact') then
        v_reason := v_resume;
      else
        select count(*), (array_agg(fl.id))[1] into v_count, v_flow from flows fl
         where fl.account_id = f.account_id and fl.name = 'Ofertas Herramientas' and fl.status = 'active' and fl.entry_node_id is not null;
        if v_count = 0 then
          v_reason := case when exists (select 1 from flows fl where fl.account_id = f.account_id and fl.name = 'Ofertas Herramientas')
                           then 'flow_not_active' else 'flow_not_found' end;
        elsif v_count > 1 then
          v_reason := 'flow_ambiguous';
        elsif not exists (
          select 1 from messages m join conversations v on v.id = m.conversation_id
           where v.account_id = f.account_id and v.contact_id = f.contact_id and m.sender_type = 'customer' and m.created_at > now() - interval '24 hours'
        ) then
          v_reason := 'whatsapp_window_closed';
        end if;
      end if;
    end if;

    if v_reason is not null then
      update order_admin_close_followups set status = 'failed', reason = v_reason, resume_result = v_resume, updated_at = now() where order_id = f.order_id;
    elsif exists (select 1 from flow_runs r where r.account_id = f.account_id and r.contact_id = f.contact_id and r.status = 'active' and r.lane = 'main') then
      -- Another conversation flow is running: it is never cut. Try again later.
      update order_admin_close_followups set status = 'pending', reason = 'active_flow_exists', resume_result = v_resume,
             next_attempt_at = now() + interval '15 minutes', updated_at = now() where order_id = f.order_id;
    else
      v_token := gen_random_uuid();
      update order_admin_close_followups set status = 'sending', reason = null, resume_result = v_resume, attempts = attempts + 1,
             claim_token = v_token, claimed_at = now(), flow_id = v_flow, updated_at = now() where order_id = f.order_id;
      v_out := v_out || jsonb_build_object('order_id', f.order_id, 'account_id', f.account_id, 'conversation_id', f.conversation_id,
                                           'closed_by', f.closed_by, 'flow_id', v_flow, 'claim_token', v_token, 'attempts', f.attempts + 1);
    end if;
  end loop;
  return v_out;
end;
$$;

alter function public.resume_contact_after_admin_close(uuid, uuid, uuid, uuid) owner to postgres;
alter function public.order_admin_closure_queue_followup() owner to postgres;
alter function public.claim_admin_close_followups(uuid, boolean, integer) owner to postgres;
revoke all on function public.resume_contact_after_admin_close(uuid, uuid, uuid, uuid), public.order_admin_closure_queue_followup(),
  public.claim_admin_close_followups(uuid, boolean, integer) from public, anon, authenticated, service_role;
grant execute on function public.claim_admin_close_followups(uuid, boolean, integer) to service_role;
reset lock_timeout;
