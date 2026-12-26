-- ============================================================
-- 20270226000000_bsuid_scheduled_messages  (CHAT-SCHEDULED-MSG-02)
--
-- A scheduled text or audio for a contact who hides their number (BSUID only).
--
-- Why a new authorization: the dispatcher is not a person replying from the Inbox, not a Flow run and not a logistics notice, so
-- none of those authorizations covers it (and none of them is touched here).
--
-- Rule:
--   * OFF by default, per business number: bsuid_pilot_scopes.agents_scheduled_messages_enabled (and the scope itself enabled).
--   * The grant is the act of scheduling (or editing) by a member with role agent or above. It is bound to the account, the
--     message row, its `version`, the contact, the conversation and the ACTIVE BSUID identity, and it expires 20 minutes after
--     the chosen time.
--   * It is spent atomically, once, by the worker that holds the row's claim_token, and only after that worker marked the send as
--     started. Everything is checked again at that moment, including the 24 h window. A failed or unknown Meta call does not give
--     it back.
--   * Server only: no client role can read or write the table or call the functions.
--
-- Additive: three columns with safe defaults, one table, three functions. Nothing is enabled by applying it.
--
-- Activate:  UPDATE bsuid_pilot_scopes SET agents_scheduled_messages_enabled = true
--              WHERE account_id = '<account>' AND phone_number_id = '<id>' AND waba_id = '<id>' AND enabled;
-- Pause:     UPDATE bsuid_pilot_scopes SET agents_scheduled_messages_enabled = false;
-- ROLLBACK:  supabase/release/bsuid-scheduled-messages-rollback.sql
-- ============================================================
-- Apply in one transaction (psql -1).
set lock_timeout = '5s';

alter table public.bsuid_pilot_scopes
  add column if not exists agents_scheduled_messages_enabled boolean not null default false,
  add column if not exists max_scheduled_per_contact_hour integer not null default 5 check (max_scheduled_per_contact_hour > 0),
  add column if not exists max_scheduled_per_hour integer not null default 60 check (max_scheduled_per_hour > 0);

create table if not exists public.bsuid_scheduled_authorizations (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.accounts(id) on delete cascade,
  message_id uuid not null references public.order_scheduled_messages(id) on delete cascade,
  message_version integer not null,
  contact_id uuid not null,
  conversation_id uuid not null,
  identity_id uuid not null,
  granted_by uuid not null,
  expires_at timestamptz not null,
  consumed_at timestamptz,
  consumed_claim_token uuid,
  revoked_at timestamptz,
  created_at timestamptz not null default now(),
  check (consumed_at is null or revoked_at is null)
);
create unique index if not exists bsuid_scheduled_authorizations_open_idx on public.bsuid_scheduled_authorizations (message_id)
  where consumed_at is null and revoked_at is null;
create index if not exists bsuid_scheduled_authorizations_message_idx on public.bsuid_scheduled_authorizations (message_id);
create index if not exists bsuid_scheduled_authorizations_recent_idx on public.bsuid_scheduled_authorizations (account_id, consumed_at)
  where consumed_at is not null;

alter table public.bsuid_scheduled_authorizations enable row level security;
revoke all on public.bsuid_scheduled_authorizations from public, anon, authenticated;
grant all on public.bsuid_scheduled_authorizations to service_role;

-- May a scheduled message be prepared for this hidden-number contact? 'ok' or the reason.
create or replace function public.bsuid_scheduled_eligible(p_account_id uuid, p_contact_id uuid)
returns text language plpgsql stable security definer set search_path = public as $$
declare v_blocked boolean;
begin
  select c.blocked into v_blocked from contacts c where c.id = p_contact_id and c.account_id = p_account_id;
  if not found then return 'contact_not_found'; end if;
  if coalesce(v_blocked, false) then return 'contact_blocked'; end if;
  if not exists (select 1 from contact_identities i
                  where i.account_id = p_account_id and i.contact_id = p_contact_id and i.kind = 'bsuid' and i.superseded_at is null) then
    return 'no_active_bsuid';
  end if;
  if not exists (select 1 from whatsapp_config w
                   join bsuid_pilot_scopes s on s.account_id = w.account_id and s.phone_number_id = w.phone_number_id and s.waba_id = w.waba_id
                  where w.account_id = p_account_id and s.enabled and s.agents_scheduled_messages_enabled) then
    return 'switch_off';
  end if;
  return 'ok';
end;
$$;

-- The grant: called by the server right after a person with access to the chat schedules or edits the message.
create or replace function public.bsuid_scheduled_authorize(p_account_id uuid, p_message_id uuid, p_user_id uuid, p_version integer)
returns text language plpgsql security definer set search_path = public as $$
declare
  m public.order_scheduled_messages%rowtype;
  v_identity uuid;
  v_verdict text;
begin
  if p_account_id is null or p_message_id is null or p_user_id is null or p_version is null then return 'invalid_request'; end if;
  select * into m from order_scheduled_messages x where x.id = p_message_id and x.account_id = p_account_id for update;
  if not found then return 'message_not_found'; end if;
  if m.status <> 'scheduled' then return 'message_not_scheduled'; end if;
  if m.version <> p_version or m.updated_by <> p_user_id then return 'message_changed'; end if;
  if not exists (select 1 from profiles p where p.user_id = p_user_id and p.account_id = p_account_id
                  and p.account_role in ('owner', 'admin', 'agent')) then
    return 'author_not_member';
  end if;
  if not exists (select 1 from conversations c where c.id = m.conversation_id and c.account_id = p_account_id and c.contact_id = m.contact_id) then
    return 'contact_mismatch';
  end if;
  v_verdict := public.bsuid_scheduled_eligible(p_account_id, m.contact_id);
  if v_verdict <> 'ok' then return v_verdict; end if;
  -- One grant per version of the message: a spent one is never replaced.
  if exists (select 1 from bsuid_scheduled_authorizations a
              where a.message_id = m.id and a.message_version = m.version and a.consumed_at is not null) then
    return 'already_consumed';
  end if;
  select i.id into v_identity from contact_identities i
   where i.account_id = p_account_id and i.contact_id = m.contact_id and i.kind = 'bsuid' and i.superseded_at is null;

  update bsuid_scheduled_authorizations set revoked_at = now() where message_id = m.id and consumed_at is null and revoked_at is null;
  insert into bsuid_scheduled_authorizations (account_id, message_id, message_version, contact_id, conversation_id, identity_id, granted_by, expires_at)
  values (p_account_id, m.id, m.version, m.contact_id, m.conversation_id, v_identity, p_user_id, m.send_at + interval '20 minutes');
  insert into contact_identity_audit (account_id, contact_id, event, origin, detail)
  values (p_account_id, m.contact_id, 'scheduled_message_authorized', 'scheduled_message',
          jsonb_build_object('message_id', m.id, 'version', m.version, 'granted_by', p_user_id));
  return 'ok';
end;
$$;

-- The spend: asked by the send core right before calling Meta. 'ok' exactly once per grant.
create or replace function public.bsuid_scheduled_send_check(
  p_account_id uuid, p_contact_id uuid, p_message_id uuid, p_conversation_id uuid, p_claim_token uuid, p_bsuid text, p_kind text, p_body text
) returns text language plpgsql security definer set search_path = public as $$
declare
  m public.order_scheduled_messages%rowtype;
  au public.bsuid_scheduled_authorizations%rowtype;
  v_identity uuid;
  v_value text;
  v_verdict text;
  v_cap_contact integer;
  v_cap_account integer;
begin
  if p_account_id is null or p_contact_id is null or p_message_id is null or p_conversation_id is null or p_claim_token is null
     or coalesce(p_bsuid, '') = '' or p_kind is null then return 'invalid_request'; end if;

  -- One check at a time per account: the hourly caps are read and spent inside this lock.
  perform pg_advisory_xact_lock(hashtextextended('bsuid_scheduled:' || p_account_id::text, 0));

  select * into m from order_scheduled_messages x where x.id = p_message_id and x.account_id = p_account_id for update;
  if not found then return 'message_not_found'; end if;
  if m.status <> 'sending' or m.send_started_at is null then return 'message_not_sending'; end if;
  if m.claim_token is distinct from p_claim_token then return 'claim_mismatch'; end if;
  if m.contact_id <> p_contact_id then return 'contact_mismatch'; end if;
  if m.conversation_id <> p_conversation_id then return 'conversation_mismatch'; end if;
  if m.kind <> p_kind or m.body is distinct from p_body then return 'content_mismatch'; end if;
  if not exists (select 1 from order_scheduled_message_settings s where s.account_id = p_account_id and s.enabled) then
    return 'feature_disabled';
  end if;
  if not exists (select 1 from conversations c where c.id = p_conversation_id and c.account_id = p_account_id and c.contact_id = p_contact_id) then
    return 'contact_mismatch';
  end if;
  v_verdict := public.bsuid_scheduled_eligible(p_account_id, p_contact_id);
  if v_verdict <> 'ok' then return v_verdict; end if;
  select i.id, i.value into v_identity, v_value from contact_identities i
   where i.account_id = p_account_id and i.contact_id = p_contact_id and i.kind = 'bsuid' and i.superseded_at is null;
  if v_value is distinct from p_bsuid then return 'identity_mismatch'; end if;

  select * into au from bsuid_scheduled_authorizations a
   where a.message_id = p_message_id and a.account_id = p_account_id and a.consumed_at is null and a.revoked_at is null for update;
  if not found then return 'not_authorized'; end if;
  if au.expires_at <= now() then return 'authorization_expired'; end if;
  if au.message_version <> m.version or au.contact_id <> p_contact_id or au.conversation_id <> p_conversation_id then
    return 'authorization_binding_mismatch';
  end if;
  if au.identity_id <> v_identity then return 'identity_changed'; end if;
  if not exists (select 1 from profiles p where p.user_id = au.granted_by and p.account_id = p_account_id
                  and p.account_role in ('owner', 'admin', 'agent')) then
    return 'author_not_member';
  end if;

  -- WhatsApp's customer service window, with the same 5 minute margin as the dispatcher.
  if not exists (select 1 from messages x join conversations c on c.id = x.conversation_id
                  where c.account_id = p_account_id and c.contact_id = p_contact_id and x.sender_type = 'customer'
                    and x.created_at > now() - interval '23 hours 55 minutes') then
    return 'window_closed';
  end if;

  select s.max_scheduled_per_contact_hour, s.max_scheduled_per_hour into v_cap_contact, v_cap_account
    from whatsapp_config w
    join bsuid_pilot_scopes s on s.account_id = w.account_id and s.phone_number_id = w.phone_number_id and s.waba_id = w.waba_id
   where w.account_id = p_account_id and s.enabled;
  if (select count(*) from bsuid_scheduled_authorizations a
       where a.account_id = p_account_id and a.contact_id = p_contact_id and a.consumed_at > now() - interval '1 hour') >= v_cap_contact
     or (select count(*) from bsuid_scheduled_authorizations a
          where a.account_id = p_account_id and a.consumed_at > now() - interval '1 hour') >= v_cap_account then
    return 'rate_limited';
  end if;

  update bsuid_scheduled_authorizations set consumed_at = now(), consumed_claim_token = p_claim_token where id = au.id;
  insert into contact_identity_audit (account_id, contact_id, event, origin, detail)
  values (p_account_id, p_contact_id, 'scheduled_message_allowed', 'scheduled_message',
          jsonb_build_object('message_id', p_message_id, 'authorization_id', au.id, 'version', m.version));
  return 'ok';
end;
$$;

alter table public.bsuid_scheduled_authorizations owner to postgres;
alter function public.bsuid_scheduled_eligible(uuid, uuid) owner to postgres;
alter function public.bsuid_scheduled_authorize(uuid, uuid, uuid, integer) owner to postgres;
alter function public.bsuid_scheduled_send_check(uuid, uuid, uuid, uuid, uuid, text, text, text) owner to postgres;
revoke all on function public.bsuid_scheduled_eligible(uuid, uuid), public.bsuid_scheduled_authorize(uuid, uuid, uuid, integer),
  public.bsuid_scheduled_send_check(uuid, uuid, uuid, uuid, uuid, text, text, text) from public, anon, authenticated;
grant execute on function public.bsuid_scheduled_eligible(uuid, uuid), public.bsuid_scheduled_authorize(uuid, uuid, uuid, integer),
  public.bsuid_scheduled_send_check(uuid, uuid, uuid, uuid, uuid, text, text, text) to service_role;
reset lock_timeout;
