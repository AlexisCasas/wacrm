-- ============================================================
-- 20270223000000_order_scheduled_messages  (ORDER-SCHEDULED-MSG-01)
--
-- A person with access to the chat of an order prepares a text or audio message for a later date; the application sends it.
--   * Off by default per account (order_scheduled_message_settings.enabled).
--   * Server only: no client role can read or write these tables or the private audio bucket. The API checks the caller's
--     conversation access before using the service role.
--   * Payment, confirmation or a customer reply never change a scheduled message: nothing here watches orders or messages.
--   * A message is edited or cancelled only while 'scheduled'. Once claimed ('sending') nobody can change it.
--   * A send that may have reached WhatsApp ends 'uncertain' and is never claimed again.
--
-- Activate:  INSERT INTO order_scheduled_message_settings (account_id, enabled) VALUES ('<account>', true)
--              ON CONFLICT (account_id) DO UPDATE SET enabled = true, updated_at = now();
-- Pause:     UPDATE order_scheduled_message_settings SET enabled = false;
-- Support:   SELECT id, status, reason, attempts, send_at FROM order_scheduled_messages WHERE status <> 'sent';
-- ROLLBACK:  supabase/release/order-scheduled-messages-rollback.sql
-- ============================================================
-- Apply in one transaction (psql -1).
set lock_timeout = '5s';

create table if not exists public.order_scheduled_message_settings (
  account_id uuid primary key references public.accounts(id) on delete cascade,
  enabled boolean not null default false,
  updated_at timestamptz not null default now()
);

create table if not exists public.order_scheduled_messages (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.accounts(id) on delete cascade,
  order_id uuid not null references public.order_confirmations(id) on delete cascade,
  contact_id uuid not null references public.contacts(id) on delete cascade,
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  kind text not null check (kind in ('text', 'audio')),
  body text,
  audio_path text,
  audio_mime text,
  audio_voice boolean not null default false,
  audio_purged_at timestamptz,
  send_at timestamptz not null,
  status text not null default 'scheduled' check (status in ('scheduled', 'sending', 'sent', 'cancelled', 'not_sent', 'uncertain')),
  reason text,
  failure_detail text,
  version integer not null default 1,
  attempts integer not null default 0,
  next_attempt_at timestamptz not null,
  claim_token uuid,
  claimed_at timestamptz,
  send_started_at timestamptz,
  history_path text,
  message_id uuid,
  request_key uuid not null,
  created_by uuid not null,
  created_by_name text not null default '',
  updated_by uuid not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  finished_at timestamptz,
  unique (account_id, request_key),
  check ((kind = 'text' and body is not null and audio_path is null) or (kind = 'audio' and audio_path is not null and body is null)),
  check (body is null or char_length(body) between 1 and 4096)
);
create index if not exists idx_order_scheduled_messages_order on public.order_scheduled_messages (account_id, order_id, send_at);
create index if not exists idx_order_scheduled_messages_due on public.order_scheduled_messages (next_attempt_at) where status = 'scheduled';
create index if not exists idx_order_scheduled_messages_sending on public.order_scheduled_messages (claimed_at) where status = 'sending';
create index if not exists idx_order_scheduled_messages_contact on public.order_scheduled_messages (contact_id);
create index if not exists idx_order_scheduled_messages_conversation on public.order_scheduled_messages (conversation_id);
create index if not exists idx_order_scheduled_messages_order_fk on public.order_scheduled_messages (order_id);

create table if not exists public.order_scheduled_message_events (
  id bigint generated always as identity primary key,
  message_id uuid not null references public.order_scheduled_messages(id) on delete cascade,
  account_id uuid not null,
  event text not null,
  actor_user_id uuid,
  reason text,
  send_at timestamptz not null,
  version integer not null,
  created_at timestamptz not null default now()
);
create index if not exists idx_order_scheduled_message_events_message on public.order_scheduled_message_events (message_id, id);

-- Storage objects to remove. No foreign keys on purpose: a row must survive the deletion of its contact, order or account.
create table if not exists public.order_scheduled_message_purges (
  id bigint generated always as identity primary key,
  account_id uuid not null,
  bucket text not null,
  path text not null,
  purge_after timestamptz not null default now(),
  attempts integer not null default 0,
  created_at timestamptz not null default now(),
  unique (bucket, path)
);
create index if not exists idx_order_scheduled_message_purges_due on public.order_scheduled_message_purges (purge_after);

alter table public.order_scheduled_message_settings enable row level security;
alter table public.order_scheduled_messages enable row level security;
alter table public.order_scheduled_message_events enable row level security;
alter table public.order_scheduled_message_purges enable row level security;
revoke all on public.order_scheduled_message_settings, public.order_scheduled_messages, public.order_scheduled_message_events,
  public.order_scheduled_message_purges from public, anon, authenticated;
grant all on public.order_scheduled_message_settings, public.order_scheduled_messages, public.order_scheduled_message_events,
  public.order_scheduled_message_purges to service_role;

-- Private bucket, no storage.objects policy: only the server (service role) reads or writes it.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('scheduled-audio', 'scheduled-audio', false, 8388608, array['audio/ogg', 'audio/mpeg', 'audio/aac', 'audio/mp4', 'audio/amr'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- Audit trail and audio retention, in the same transaction as the change itself.
create or replace function public.order_scheduled_message_audit() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_event text; v_actor uuid;
begin
  if tg_op = 'INSERT' then
    v_event := 'created'; v_actor := new.created_by;
  elsif new.status is distinct from old.status then
    v_event := case when new.status = 'scheduled' then 'retry_scheduled' else new.status end;
    v_actor := case when new.status = 'cancelled' then new.updated_by end;
  elsif new.version is distinct from old.version then
    v_event := 'edited'; v_actor := new.updated_by;
  end if;
  if v_event is not null then
    insert into order_scheduled_message_events (message_id, account_id, event, actor_user_id, reason, send_at, version)
    values (new.id, new.account_id, v_event, v_actor, new.reason, new.send_at, new.version);
  end if;

  if tg_op = 'UPDATE' then
    -- A replaced audio goes at once.
    if old.audio_path is not null and old.audio_path is distinct from new.audio_path then
      insert into order_scheduled_message_purges (account_id, bucket, path) values (old.account_id, 'scheduled-audio', old.audio_path)
      on conflict (bucket, path) do nothing;
    end if;
    -- Finished messages: the private original is kept a while (sent: the history has its own copy, one day is enough).
    if new.audio_path is not null and new.status is distinct from old.status and new.status in ('sent', 'cancelled', 'not_sent', 'uncertain') then
      insert into order_scheduled_message_purges (account_id, bucket, path, purge_after)
      values (new.account_id, 'scheduled-audio', new.audio_path,
              now() + case new.status when 'sent' then interval '1 day' when 'uncertain' then interval '30 days' else interval '7 days' end)
      on conflict (bucket, path) do nothing;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists order_scheduled_message_audit on public.order_scheduled_messages;
create trigger order_scheduled_message_audit after insert or update on public.order_scheduled_messages
  for each row execute function public.order_scheduled_message_audit();

-- Contact, chat, order or account deletion (all cascade here): the audio files are queued for removal in the same transaction.
create or replace function public.order_scheduled_message_queue_purge() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.audio_path is not null then
    insert into order_scheduled_message_purges (account_id, bucket, path) values (old.account_id, 'scheduled-audio', old.audio_path)
    on conflict (bucket, path) do update set purge_after = now();
  end if;
  -- The history copy: the application removes it only if no message uses it.
  if old.history_path is not null then
    insert into order_scheduled_message_purges (account_id, bucket, path) values (old.account_id, 'chat-media', old.history_path)
    on conflict (bucket, path) do nothing;
  end if;
  return old;
end;
$$;
drop trigger if exists order_scheduled_message_queue_purge on public.order_scheduled_messages;
create trigger order_scheduled_message_queue_purge after delete on public.order_scheduled_messages
  for each row execute function public.order_scheduled_message_queue_purge();

-- Takes due messages for one worker. Also settles what can no longer be sent:
--   * a worker that died before calling WhatsApp: back to 'scheduled' (nothing left the server);
--   * a worker that died after that point: 'uncertain', never taken again;
--   * more than 15 minutes late: 'not_sent';
--   * the author no longer belongs to the account: 'not_sent'.
create or replace function public.claim_order_scheduled_messages(p_limit integer default 1)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  m public.order_scheduled_messages%rowtype;
  v_out jsonb := '[]'::jsonb;
  v_token uuid;
begin
  if p_limit is null or p_limit < 1 or p_limit > 25 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;

  update order_scheduled_messages
     set status = case when send_started_at is null then 'scheduled' else 'uncertain' end,
         reason = case when send_started_at is null then 'worker_interrupted' else 'send_interrupted' end,
         finished_at = case when send_started_at is null then null else now() end,
         claim_token = null, updated_at = now()
   where id in (select x.id from order_scheduled_messages x
                 where x.status = 'sending' and x.claimed_at < now() - interval '10 minutes' for update skip locked);

  update order_scheduled_messages
     set status = 'not_sent',
         reason = case when exists (select 1 from order_scheduled_message_settings s where s.account_id = order_scheduled_messages.account_id and s.enabled)
                       then 'late' else 'feature_disabled' end,
         finished_at = now(), updated_at = now()
   where id in (select x.id from order_scheduled_messages x
                 where x.status = 'scheduled' and x.send_at < now() - interval '15 minutes' for update skip locked);

  for m in
    select x.* from order_scheduled_messages x
     where x.status = 'scheduled' and x.next_attempt_at <= now()
       and exists (select 1 from order_scheduled_message_settings s where s.account_id = x.account_id and s.enabled)
     order by x.next_attempt_at
     limit p_limit
     for update skip locked
  loop
    if not exists (select 1 from profiles p where p.user_id = m.created_by and p.account_id = m.account_id
                    and p.account_role in ('owner', 'admin', 'agent')) then
      update order_scheduled_messages set status = 'not_sent', reason = 'author_not_member', finished_at = now(), updated_at = now() where id = m.id;
      continue;
    end if;
    v_token := gen_random_uuid();
    update order_scheduled_messages
       set status = 'sending', reason = null, failure_detail = null, attempts = attempts + 1,
           claim_token = v_token, claimed_at = now(), send_started_at = null, updated_at = now()
     where id = m.id;
    v_out := v_out || jsonb_build_object('id', m.id, 'account_id', m.account_id, 'contact_id', m.contact_id,
      'conversation_id', m.conversation_id, 'kind', m.kind, 'body', m.body, 'audio_path', m.audio_path, 'audio_mime', m.audio_mime,
      'audio_voice', m.audio_voice, 'send_at', m.send_at, 'created_by', m.created_by, 'claim_token', v_token, 'attempts', m.attempts + 1);
  end loop;
  return v_out;
end;
$$;

alter table public.order_scheduled_message_settings owner to postgres;
alter table public.order_scheduled_messages owner to postgres;
alter table public.order_scheduled_message_events owner to postgres;
alter table public.order_scheduled_message_purges owner to postgres;
alter function public.order_scheduled_message_audit() owner to postgres;
alter function public.order_scheduled_message_queue_purge() owner to postgres;
alter function public.claim_order_scheduled_messages(integer) owner to postgres;
revoke all on function public.order_scheduled_message_audit(), public.order_scheduled_message_queue_purge(),
  public.claim_order_scheduled_messages(integer) from public, anon, authenticated, service_role;
grant execute on function public.claim_order_scheduled_messages(integer) to service_role;
reset lock_timeout;
