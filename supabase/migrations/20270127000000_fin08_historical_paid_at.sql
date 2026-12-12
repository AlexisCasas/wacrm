-- ============================================================
-- 20270127000000_fin08_historical_paid_at  (FIN-08)
--
-- Supervised reconciliation of the historical balance of orders that were closed administratively BEFORE the financial ledger could close them.
-- The collection date of that money is UNKNOWN and is never invented: order_payments.paid_at becomes nullable ONLY for source = 'historical_formal_close'
-- (explicit precision 'unknown', original closure reference, run reference, no method / operation / voucher). The normal payment RPCs are NOT changed:
-- register_order_payment and correct_order_payment keep rejecting a NULL paid_at. A date that is verified later goes to an append-only table.
--   * order_financials.financial_origin: 'historical_formal_close' orders are skipped by order_payments_evaluate_finalization (no finalization, no routing, no
--     "physically delivered" claim). order_financials.paid_at keeps its meaning: the moment the SYSTEM became fully paid (here: the reconciliation), NOT a collection date.
--   * fin08_reconciliation_runs / _items: append-only audit of each run (manifest and SQL hashes, written PEN attestation reference, per-order outcome and before-image).
--   * fin08_historical_facts: the same hold rules as the FIN-07 dry-run (plus 'no_physical_delivery_review' and the PEN attestation) evaluated inside the transaction.
--   * fin08_reconcile_historical_order: ONE transaction per order; supervisor only; service_role only. It changes money only: no tracking stop, no incident change,
--     no message, no guide, no routing. Undo = the existing void_order_payment (supervisor), which also restores financial_origin = 'normal'.
-- Additive: no existing row is updated, nothing is backfilled, and the migration is inert until a run is opened.
-- ============================================================
-- (no BEGIN / COMMIT: the migration runner wraps the file in ONE transaction, so a failure leaves nothing behind)

-- ---------- order_payments: nullable paid_at only for the historical source ----------
alter table public.order_payments alter column paid_at drop not null;
alter table public.order_payments add column if not exists paid_at_precision text not null default 'exact';
alter table public.order_payments add column if not exists historical_closure_at timestamptz;
alter table public.order_payments add column if not exists reconciliation_run_id uuid;

alter table public.order_payments drop constraint if exists order_payments_paid_at_precision_check;
alter table public.order_payments add constraint order_payments_paid_at_precision_check check (paid_at_precision in ('exact', 'unknown'));

alter table public.order_payments drop constraint if exists order_payments_paid_at_shape;
alter table public.order_payments add constraint order_payments_paid_at_shape check (
  (paid_at_precision = 'exact' AND paid_at IS NOT NULL AND source <> 'historical_formal_close')
  OR
  (paid_at_precision = 'unknown' AND paid_at IS NULL AND source = 'historical_formal_close'
   AND historical_closure_at IS NOT NULL AND reconciliation_run_id IS NOT NULL
   AND method IS NULL AND operation_number IS NULL AND evidence_document_id IS NULL
   AND kind IN ('balance', 'full') AND status IN ('confirmed', 'voided'))
);

create unique index if not exists order_payments_one_live_historical on public.order_payments (account_id, order_id)
  where source = 'historical_formal_close' and status = 'confirmed';

-- ---------- the audit tables ----------
create table if not exists public.fin08_reconciliation_runs (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.accounts (id),
  manifest_sha256 text not null check (manifest_sha256 ~ '^[0-9a-f]{64}$'),
  sql_sha256 text not null check (sql_sha256 ~ '^[0-9a-f]{64}$'),
  cutoff timestamptz not null,
  pen_attestation_ref text not null check (char_length(btrim(pen_attestation_ref)) between 3 and 200),
  opened_by uuid not null,
  opened_by_name text not null,
  opened_at timestamptz not null default clock_timestamp(),
  finished_at timestamptz,
  totals jsonb
);
alter table public.fin08_reconciliation_runs enable row level security;
revoke all on public.fin08_reconciliation_runs from public, anon, authenticated;
grant all on public.fin08_reconciliation_runs to service_role;

alter table public.order_payments drop constraint if exists order_payments_reconciliation_run_fk;
alter table public.order_payments add constraint order_payments_reconciliation_run_fk foreign key (reconciliation_run_id) references public.fin08_reconciliation_runs (id);

create table if not exists public.fin08_reconciliation_items (
  id uuid primary key default gen_random_uuid(),
  run_id uuid not null references public.fin08_reconciliation_runs (id),
  account_id uuid not null,
  order_id uuid not null,
  outcome text not null check (outcome in ('reconciled', 'no_new_payment', 'already_reconciled', 'skipped_held', 'skipped_changed')),
  payment_id uuid,
  amount numeric(12, 2),
  blockers text[] not null default '{}',
  before_image jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default clock_timestamp(),
  constraint fin08_reconciliation_items_once unique (run_id, order_id)
);
alter table public.fin08_reconciliation_items enable row level security;
revoke all on public.fin08_reconciliation_items from public, anon, authenticated;
grant all on public.fin08_reconciliation_items to service_role;

create or replace function public.fin08_append_only() returns trigger language plpgsql set search_path = public as $g$
begin
  raise exception '% is append-only', tg_table_name using errcode = '42501';
end;
$g$;
drop trigger if exists fin08_reconciliation_items_guard on public.fin08_reconciliation_items;
create trigger fin08_reconciliation_items_guard before update or delete on public.fin08_reconciliation_items for each row execute function public.fin08_append_only();

create or replace function public.fin08_runs_guard() returns trigger language plpgsql set search_path = public as $g$
begin
  if tg_op = 'DELETE' then raise exception 'fin08_reconciliation_runs is append-only' using errcode = '42501'; end if;
  if old.finished_at is not null
     or new.id is distinct from old.id or new.account_id is distinct from old.account_id or new.manifest_sha256 is distinct from old.manifest_sha256
     or new.sql_sha256 is distinct from old.sql_sha256 or new.cutoff is distinct from old.cutoff or new.pen_attestation_ref is distinct from old.pen_attestation_ref
     or new.opened_by is distinct from old.opened_by or new.opened_at is distinct from old.opened_at then
    raise exception 'fin08_reconciliation_runs is append-only' using errcode = '42501';
  end if;
  return new;
end;
$g$;
drop trigger if exists fin08_runs_guard on public.fin08_reconciliation_runs;
create trigger fin08_runs_guard before update or delete on public.fin08_reconciliation_runs for each row execute function public.fin08_runs_guard();

-- A collection date verified AFTER the reconciliation: append-only, the payment row itself stays immutable.
create table if not exists public.order_payment_historical_dates (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null,
  order_id uuid not null,
  payment_id uuid not null unique references public.order_payments (id),
  paid_at timestamptz not null,
  evidence_document_id uuid references public.order_documents (id),
  note text check (note is null or char_length(note) <= 300),
  verified_by uuid not null,
  verified_by_name text not null,
  verified_at timestamptz not null default clock_timestamp()
);
alter table public.order_payment_historical_dates enable row level security;
revoke all on public.order_payment_historical_dates from public, anon, authenticated;
grant select on public.order_payment_historical_dates to authenticated;
grant all on public.order_payment_historical_dates to service_role;
drop policy if exists order_payment_historical_dates_select on public.order_payment_historical_dates;
create policy order_payment_historical_dates_select on public.order_payment_historical_dates for select using (public.order_payments_access(account_id));
drop trigger if exists order_payment_historical_dates_guard on public.order_payment_historical_dates;
create trigger order_payment_historical_dates_guard before update or delete on public.order_payment_historical_dates for each row execute function public.fin08_append_only();

-- ---------- order_financials: origin ----------
alter table public.order_financials add column if not exists financial_origin text not null default 'normal';
alter table public.order_financials drop constraint if exists order_financials_origin_check;
alter table public.order_financials add constraint order_financials_origin_check check (financial_origin in ('normal', 'historical_formal_close'));
alter table public.order_financials drop constraint if exists order_financials_origin_shape;
alter table public.order_financials add constraint order_financials_origin_shape check (financial_origin = 'normal' or financial_status = 'paid');

-- ---------- two more event types ----------
alter table public.order_payment_events drop constraint if exists order_payment_events_type_check;
alter table public.order_payment_events add constraint order_payment_events_type_check check (event_type = any (array[
  'payment_registered', 'payment_confirmed', 'payment_rejected', 'payment_voided', 'payment_corrected', 'overpayment_exception',
  'finalization_marked', 'finalization_cleared', 'finalization_revoked_after_return', 'order_delivered_manual',
  'historical_reconciled', 'historical_paid_date_recorded']::text[]));

-- ---------- order_payments_guard: the production definition plus the three new immutable columns ----------
create or replace function public.order_payments_guard() returns trigger language plpgsql set search_path = public as $g$
begin
  if tg_op = 'DELETE' then
    if public.order_logistics_history_protected(old.account_id, old.order_id) then
      raise exception 'order_payments rows cannot be deleted' using errcode = '42501';
    end if;
    return old;
  end if;
  -- the money data of a payment is IMMUTABLE for ever: a mistake is rejected / voided and registered again (a correction), never edited.
  if new.id is distinct from old.id or new.account_id is distinct from old.account_id or new.order_id is distinct from old.order_id
     or new.request_key is distinct from old.request_key or new.amount is distinct from old.amount or new.currency is distinct from old.currency
     or new.kind is distinct from old.kind or new.method is distinct from old.method or new.operation_number is distinct from old.operation_number
     or new.paid_at is distinct from old.paid_at or new.evidence_document_id is distinct from old.evidence_document_id or new.notes is distinct from old.notes
     or new.source is distinct from old.source or new.supersedes_payment_id is distinct from old.supersedes_payment_id
     or new.registered_by is distinct from old.registered_by or new.registered_at is distinct from old.registered_at or new.created_at is distinct from old.created_at
     or new.paid_at_precision is distinct from old.paid_at_precision or new.historical_closure_at is distinct from old.historical_closure_at
     or new.reconciliation_run_id is distinct from old.reconciliation_run_id then
    raise exception 'payment data is immutable' using errcode = '42501';
  end if;
  if new.status is distinct from old.status then
    if not ((old.status = 'recorded' and new.status in ('confirmed', 'rejected')) or (old.status = 'confirmed' and new.status = 'voided')) then
      raise exception 'illegal payment transition % -> %', old.status, new.status using errcode = '22023';
    end if;
  elsif old.status in ('rejected', 'voided') then
    raise exception 'a % payment is final', old.status using errcode = '42501';
  end if;
  new.updated_at := now();
  return new;
end;
$g$;

-- ---------- order_payments_recalc: the production definition; the origin is dropped as soon as the order is not paid any more ----------
create or replace function public.order_payments_recalc(p_account uuid, p_order uuid, p_now timestamptz)
returns jsonb language plpgsql security definer set search_path = public as $f$
declare
  f public.order_financials%rowtype;
  v_total numeric(12, 2);
  v_paid numeric(12, 2);
  v_status text;
  v_paid_at timestamptz;
begin
  select * into f from public.order_financials x where x.order_id = p_order and x.account_id = p_account for update;
  if not found then raise exception 'not_tracked' using errcode = '22023'; end if;
  select o.price into v_total from public.order_confirmations o where o.id = p_order and o.account_id = p_account;
  select coalesce(sum(pm.amount), 0) into v_paid from public.order_payments pm where pm.order_id = p_order and pm.account_id = p_account and pm.status = 'confirmed';
  v_status := case when v_paid = 0 then 'unpaid' when v_paid >= v_total then 'paid' else 'partially_paid' end;
  v_paid_at := case when v_status <> 'paid' then null when f.financial_status = 'paid' then f.paid_at else p_now end;
  update public.order_financials set paid_confirmed = v_paid, financial_status = v_status, paid_at = v_paid_at,
         financial_origin = case when v_status = 'paid' then f.financial_origin else 'normal' end, version = version + 1, updated_at = now()
   where order_id = p_order;
  return jsonb_build_object(
    'total', v_total, 'paid_before', f.paid_confirmed, 'paid_after', v_paid, 'status_before', f.financial_status, 'status_after', v_status,
    'balance_before', greatest(v_total - f.paid_confirmed, 0), 'balance_after', greatest(v_total - v_paid, 0), 'paid_at', v_paid_at);
end;
$f$;

-- ---------- order_payments_evaluate_finalization: a historical reconciliation is NOT a physical finalization ----------
create or replace function public.order_payments_evaluate_finalization(p_account uuid, p_order uuid, p_actor uuid, p_actor_name text, p_now timestamptz)
returns text language plpgsql security definer set search_path = public as $f$
declare
  f public.order_financials%rowtype;
  z public.order_finalizations%rowtype;
  d record;
  v_at timestamptz;
  v_res jsonb;
  v_total numeric(12, 2);
begin
  if not coalesce((select ps.order_payments_enabled from public.order_payment_settings ps where ps.account_id = p_account), false)
     or not coalesce((select s.logistics_mvp_enabled from public.order_integration_settings s where s.account_id = p_account), false) then
    return 'disabled';
  end if;
  select * into f from public.order_financials x where x.order_id = p_order and x.account_id = p_account;
  if not found then return 'not_tracked'; end if;
  if f.financial_origin = 'historical_formal_close' then return 'historical_skip'; end if;
  select * into d from public.order_delivery_info(p_account, p_order);
  select * into z from public.order_finalizations x where x.order_id = p_order and x.account_id = p_account;
  select o.price into v_total from public.order_confirmations o where o.id = p_order;

  if f.financial_status = 'paid' and d.delivered then
    v_at := greatest(f.paid_at, d.delivered_at);
    if not found or z.order_id is null or z.return_state = 'skipped_cleared' then
      v_res := public.mark_order_finalized(p_account, p_order, 'pr06_paid_and_delivered', p_actor, v_at);
      if coalesce((v_res->>'created')::boolean, false) or coalesce((v_res->>'reopened')::boolean, false) then
        perform public.order_payments_log(p_account, p_order, null, 'finalization_marked', p_actor, p_actor_name, null, null, null, f.paid_confirmed, f.paid_confirmed,
          0, 0, f.financial_status, f.financial_status, null, null, jsonb_build_object('finalized_at', v_at, 'delivered_source', d.source, 'paid_at', f.paid_at, 'delivered_at', d.delivered_at), p_now);
        return 'marked';
      end if;
    end if;
    return 'already';
  end if;

  -- the order is NOT (or no longer) completely finalized
  if z.order_id is not null and z.source = 'pr06_paid_and_delivered' then
    if z.return_state = 'pending' then
      perform public.clear_order_finalized(p_account, p_order, 'payment_reverted', p_now);
      perform public.order_payments_log(p_account, p_order, null, 'finalization_cleared', p_actor, p_actor_name, null, null, null, f.paid_confirmed, f.paid_confirmed,
        greatest(v_total - f.paid_confirmed, 0), greatest(v_total - f.paid_confirmed, 0), f.financial_status, f.financial_status, null, 'payment_reverted', '{}'::jsonb, p_now);
      return 'cleared';
    elsif z.return_state = 'returned' then
      -- the conversation already went back to Comercial: it is NOT moved again; the fact is recorded
      perform public.order_payments_log(p_account, p_order, null, 'finalization_revoked_after_return', p_actor, p_actor_name, null, null, null, f.paid_confirmed, f.paid_confirmed,
        greatest(v_total - f.paid_confirmed, 0), greatest(v_total - f.paid_confirmed, 0), f.financial_status, f.financial_status, null, 'payment_reverted_after_return', '{}'::jsonb, p_now);
      return 'revoked_after_return';
    end if;
  end if;
  return 'not_finalized';
end;
$f$;

-- ---------- the facts / hold rules of the FIN-07 dry-run, evaluated inside the transaction ----------
create or replace function public.fin08_historical_facts(p_account uuid, p_order uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $f$
declare
  c public.order_admin_closures%rowtype;
  fin public.order_financials%rowtype;
  sh public.order_shipments%rowtype;
  v_has_ship boolean;
  v_price numeric;
  v_currency text;
  v_confirmed numeric(12, 2);
  v_recorded bigint;
  v_cur_mismatch boolean;
  v_contra boolean;
  v_hash text;
  v_life boolean := false;
  v_manual_delivered boolean;
  v_delivered boolean;
  v_ordinary integer;
  v_independent integer;
  v_ambiguous bigint;
  v_balance numeric(12, 2);
  v_enabled boolean;
  v_voucher boolean;
  v_b text[] := '{}';
begin
  select * into c from public.order_admin_closures x where x.order_id = p_order and x.account_id = p_account;
  if not found then return jsonb_build_object('closed', false, 'blockers', to_jsonb(array['not_closed']::text[])); end if;
  select o.price, nullif(upper(btrim(to_jsonb(o)->>'currency')), '') into v_price, v_currency from public.order_confirmations o where o.id = p_order and o.account_id = p_account;
  select * into fin from public.order_financials x where x.order_id = p_order and x.account_id = p_account;

  select coalesce(sum(p.amount) filter (where p.status = 'confirmed'), 0)::numeric(12, 2), count(*) filter (where p.status = 'recorded'),
         coalesce(bool_or(p.currency is distinct from 'PEN'), false),
         coalesce(bool_or(p.voided_at >= c.closed_at or p.rejected_at >= c.closed_at or (p.supersedes_payment_id is not null and p.created_at >= c.closed_at)), false),
         encode(sha256(convert_to(coalesce(jsonb_agg(jsonb_build_array(p.id, p.row_version, p.amount, p.currency, p.status, p.source, p.paid_at, p.confirmed_at, p.voided_at, p.rejected_at) order by p.id), '[]'::jsonb)::text, 'UTF8')), 'hex')
    into v_confirmed, v_recorded, v_cur_mismatch, v_contra, v_hash
    from public.order_payments p where p.account_id = p_account and p.order_id = p_order;
  v_balance := case when fin.order_id is null then null else greatest(v_price - v_confirmed, 0) end;

  select * into sh from public.order_shipments s where s.order_id = p_order and s.account_id = p_account;
  v_has_ship := found;
  v_manual_delivered := exists (select 1 from public.order_manual_deliveries d where d.account_id = p_account and d.order_id = p_order);
  v_delivered := (v_has_ship and (coalesce(sh.logistic_status = 'delivered', false) or coalesce(sh.tracking_state = 'delivered', false))) or v_manual_delivered;

  select count(*) filter (where i.status <> 'resolved' and i.type_code in ('AUD-01','AUD-02','AUD-03','AUD-04','AUD-05','AUD-06','AUD-07','AUD-08','AUD-09','AUD-10','AUD-13','AUD-14')),
         count(*) filter (where i.status <> 'resolved' and i.type_code not in ('AUD-01','AUD-02','AUD-03','AUD-04','AUD-05','AUD-06','AUD-07','AUD-08','AUD-09','AUD-10','AUD-13','AUD-14'))
    into v_ordinary, v_independent
    from public.logistics_incidents i
   where i.account_id = p_account and (i.order_id = p_order or (i.subject_kind = 'document' and exists (select 1 from public.order_documents d where d.account_id = p_account and d.order_id = p_order and d.id = i.subject_id)));

  v_ambiguous := (select count(*) from public.order_shipment_messages m where m.account_id = p_account and m.order_id = p_order and m.status in ('sending', 'uncertain'))
               + (select count(*) from public.order_shipment_voucher_messages m where m.account_id = p_account and m.order_id = p_order and m.status in ('sending', 'uncertain'))
               + (select count(*) from public.shalom_pickup_notices m where m.account_id = p_account and m.order_id = p_order and m.status in ('sending', 'uncertain'));
  v_enabled := coalesce((select s.order_payments_enabled from public.order_payment_settings s where s.account_id = p_account), false)
           and coalesce((select s.logistics_mvp_enabled from public.order_integration_settings s where s.account_id = p_account), false);
  v_voucher := exists (select 1 from public.order_logistics x join public.order_documents d on d.id = x.voucher_document_id and d.account_id = x.account_id and d.order_id = x.order_id
                        where x.account_id = p_account and x.order_id = p_order and d.kind = 'voucher' and d.status = 'validated');
  if to_regclass('public.fin06_order_events') is not null then
    execute 'select exists (select 1 from public.fin06_order_events e where e.account_id = $1 and e.order_id = $2)' into v_life using p_account, p_order;
  end if;

  if v_life then v_b := array_append(v_b, 'v2_lifecycle_excluded'::text); end if;
  if exists (select 1 from public.order_cancellations x where x.account_id = p_account and x.order_id = p_order) then v_b := array_append(v_b, 'cancelled'::text); end if;
  if exists (select 1 from public.confirmed_order_list_exclusions x where x.account_id = p_account and x.order_id = p_order) then v_b := array_append(v_b, 'list_excluded'::text); end if;
  if not v_enabled then v_b := array_append(v_b, 'feature_disabled'::text); end if;
  if not v_voucher then v_b := array_append(v_b, 'voucher_not_validated_now'::text); end if;
  if fin.order_id is null then v_b := array_append(v_b, 'not_tracked'::text); end if;
  if v_price is null or v_price <= 0 or v_price > 9999999.99 then v_b := array_append(v_b, 'invalid_total'::text); end if;
  if fin.order_id is not null and v_price > 0 and (fin.paid_confirmed is distinct from v_confirmed
     or fin.financial_status is distinct from case when v_confirmed = 0 then 'unpaid' when v_confirmed >= v_price then 'paid' else 'partially_paid' end) then v_b := array_append(v_b, 'financial_inconsistent'::text); end if;
  if v_confirmed > v_price then v_b := array_append(v_b, 'overpayment_review'::text); end if;
  if v_recorded > 0 then v_b := array_append(v_b, 'payment_under_review'::text); end if;
  if exists (select 1 from public.order_total_corrections x where x.account_id = p_account and x.order_id = p_order and x.created_at >= c.closed_at) or v_contra
     or exists (select 1 from public.order_payment_events x where x.account_id = p_account and x.order_id = p_order and x.created_at >= c.closed_at
                and x.event_type in ('payment_voided', 'payment_corrected', 'payment_rejected', 'finalization_revoked_after_return')) then v_b := array_append(v_b, 'post_close_financial_change'::text); end if;
  if v_cur_mismatch or (v_currency is not null and v_currency <> 'PEN') then v_b := array_append(v_b, 'currency_conflict'::text); end if;
  if exists (select 1 from public.order_cancellation_refunds x where x.account_id = p_account and x.order_id = p_order)
     or exists (select 1 from public.order_advance_decisions x where x.account_id = p_account and x.order_id = p_order) then v_b := array_append(v_b, 'refund_or_advance_history'::text); end if;
  if exists (select 1 from public.late_cancellation_requests x where x.account_id = p_account and x.order_id = p_order)
     or exists (select 1 from public.non_pickup_cases x where x.account_id = p_account and x.order_id = p_order)
     or exists (select 1 from public.non_pickup_recovered_units x where x.account_id = p_account and x.order_id = p_order) or v_independent > 0 then v_b := array_append(v_b, 'independent_workflow_review'::text); end if;
  if v_ambiguous > 0 then v_b := array_append(v_b, 'inflight_or_uncertain_message'::text); end if;
  if v_has_ship and (sh.claim_token is not null or sh.lease_until is not null) then v_b := array_append(v_b, 'shipment_claim_present'::text); end if;
  -- owner decision (2026-12-12): an order without physical delivery is held for a separate review, never reconciled here
  if not v_delivered then v_b := array_append(v_b, 'no_physical_delivery_review'::text); end if;
  if v_delivered and v_has_ship and (sh.next_poll_at is not null or sh.tracking_state in ('active', 'requires_attention')) then v_b := array_append(v_b, 'delivery_tracking_inconsistent'::text); end if;
  if fin.financial_origin = 'historical_formal_close' then v_b := array_append(v_b, 'already_historical'::text); end if;

  return jsonb_build_object('closed', true, 'closed_at', c.closed_at, 'total', v_price::text, 'ledger_paid', v_confirmed::text, 'balance', v_balance::text,
    'ledger_hash', v_hash, 'financial_status', fin.financial_status, 'financial_version', fin.version, 'delivered', v_delivered,
    'ordinary_incidents_open', v_ordinary, 'blockers', to_jsonb(v_b));
end;
$f$;

-- ---------- run lifecycle ----------
create or replace function public.fin08_open_reconciliation_run(p_account uuid, p_actor uuid, p_manifest_sha256 text, p_sql_sha256 text, p_cutoff timestamptz, p_pen_attestation_ref text)
returns uuid language plpgsql security definer set search_path = public as $f$
declare
  a record;
  v_id uuid;
begin
  select * into a from public.order_payments_actor(p_account, p_actor);
  if a.actor_role <> 'supervisor' then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_pen_attestation_ref is null or char_length(btrim(p_pen_attestation_ref)) < 3 then raise exception 'pen_attestation_required' using errcode = '22023'; end if;
  insert into public.fin08_reconciliation_runs (account_id, manifest_sha256, sql_sha256, cutoff, pen_attestation_ref, opened_by, opened_by_name)
  values (p_account, p_manifest_sha256, p_sql_sha256, p_cutoff, btrim(p_pen_attestation_ref), p_actor, a.actor_name) returning id into v_id;
  return v_id;
end;
$f$;

create or replace function public.fin08_close_reconciliation_run(p_account uuid, p_actor uuid, p_run uuid)
returns jsonb language plpgsql security definer set search_path = public as $f$
declare
  a record;
  v_totals jsonb;
begin
  select * into a from public.order_payments_actor(p_account, p_actor);
  if a.actor_role <> 'supervisor' then raise exception 'forbidden' using errcode = '42501'; end if;
  perform 1 from public.fin08_reconciliation_runs r where r.id = p_run and r.account_id = p_account and r.finished_at is null for update;
  if not found then raise exception 'run_not_open' using errcode = '22023'; end if;
  select coalesce(jsonb_object_agg(outcome, n), '{}'::jsonb) into v_totals from (select outcome, count(*) n from public.fin08_reconciliation_items where run_id = p_run group by 1) t;
  update public.fin08_reconciliation_runs set finished_at = clock_timestamp(), totals = v_totals where id = p_run;
  return v_totals;
end;
$f$;

-- ---------- the reconciliation of ONE order ----------
create or replace function public.fin08_reconcile_historical_order(
  p_account uuid, p_actor uuid, p_order uuid, p_run uuid, p_expected_closed_at timestamptz, p_expected_total text, p_expected_ledger_hash text, p_now timestamptz default clock_timestamp())
returns jsonb language plpgsql security definer set search_path = public as $f$
declare
  a record;
  r public.fin08_reconciliation_runs%rowtype;
  it public.fin08_reconciliation_items%rowtype;
  fin public.order_financials%rowtype;
  v jsonb;
  v_blockers text[];
  v_total numeric(12, 2);
  v_paid numeric(12, 2);
  v_balance numeric(12, 2);
  v_payment uuid;
  v_calc jsonb;
  v_outcome text;
begin
  select * into a from public.order_payments_actor(p_account, p_actor);
  if a.actor_role <> 'supervisor' then raise exception 'forbidden' using errcode = '42501'; end if;
  select * into r from public.fin08_reconciliation_runs x where x.id = p_run and x.account_id = p_account;
  if not found or r.finished_at is not null then raise exception 'run_not_open' using errcode = '22023'; end if;

  perform public.order_payments_lock(p_order);
  select * into it from public.fin08_reconciliation_items x where x.run_id = p_run and x.order_id = p_order;
  if found then return jsonb_build_object('ok', true, 'changed', false, 'outcome', it.outcome, 'payment_id', it.payment_id); end if;

  select * into fin from public.order_financials x where x.order_id = p_order and x.account_id = p_account for update;
  v := public.fin08_historical_facts(p_account, p_order);
  v_blockers := array(select jsonb_array_elements_text(v->'blockers'));

  if 'already_historical' in (select unnest(v_blockers)) then
    insert into public.fin08_reconciliation_items (run_id, account_id, order_id, outcome, blockers, before_image) values (p_run, p_account, p_order, 'already_reconciled', v_blockers, v);
    return jsonb_build_object('ok', true, 'changed', false, 'outcome', 'already_reconciled');
  end if;
  if cardinality(v_blockers) > 0 then
    insert into public.fin08_reconciliation_items (run_id, account_id, order_id, outcome, blockers, before_image) values (p_run, p_account, p_order, 'skipped_held', v_blockers, v);
    return jsonb_build_object('ok', true, 'changed', false, 'outcome', 'skipped_held', 'blockers', to_jsonb(v_blockers));
  end if;
  if (v->>'closed_at')::timestamptz is distinct from p_expected_closed_at or v->>'total' is distinct from p_expected_total or v->>'ledger_hash' is distinct from p_expected_ledger_hash then
    insert into public.fin08_reconciliation_items (run_id, account_id, order_id, outcome, blockers, before_image) values (p_run, p_account, p_order, 'skipped_changed', '{}', v);
    return jsonb_build_object('ok', true, 'changed', false, 'outcome', 'skipped_changed');
  end if;

  v_total := (v->>'total')::numeric;
  v_paid := (v->>'ledger_paid')::numeric;
  v_balance := greatest(v_total - v_paid, 0);
  if v_balance <= 0 then
    insert into public.fin08_reconciliation_items (run_id, account_id, order_id, outcome, before_image) values (p_run, p_account, p_order, 'no_new_payment', v);
    return jsonb_build_object('ok', true, 'changed', false, 'outcome', 'no_new_payment');
  end if;

  insert into public.order_payments (account_id, order_id, request_key, amount, currency, kind, method, operation_number, paid_at, paid_at_precision, status, evidence_document_id, notes, source,
    registered_by, registered_by_name, registered_at, confirmed_by, confirmed_by_name, confirmed_at, historical_closure_at, reconciliation_run_id)
  values (p_account, p_order, 'fin08:hist:' || p_order::text || ':' || p_run::text, v_balance, 'PEN', case when v_paid = 0 then 'full' else 'balance' end, null, null, null, 'unknown', 'confirmed', null,
    'Cierre formal historico; fecha de cobro desconocida', 'historical_formal_close', p_actor, a.actor_name, p_now, p_actor, a.actor_name, p_now, (v->>'closed_at')::timestamptz, p_run)
  returning id into v_payment;

  v_calc := public.order_payments_recalc(p_account, p_order, p_now);
  update public.order_financials set financial_origin = 'historical_formal_close' where order_id = p_order and account_id = p_account and financial_status = 'paid';

  perform public.order_payments_log(p_account, p_order, v_payment, 'payment_registered', p_actor, a.actor_name, v_balance, null, 'confirmed',
    (v_calc->>'paid_before')::numeric, (v_calc->>'paid_before')::numeric, (v_calc->>'balance_before')::numeric, (v_calc->>'balance_before')::numeric,
    v_calc->>'status_before', v_calc->>'status_before', null, null, jsonb_build_object('origin', 'historical_formal_close', 'run', p_run), p_now);
  perform public.order_payments_log(p_account, p_order, v_payment, 'payment_confirmed', p_actor, a.actor_name, v_balance, 'recorded', 'confirmed',
    (v_calc->>'paid_before')::numeric, (v_calc->>'paid_after')::numeric, (v_calc->>'balance_before')::numeric, (v_calc->>'balance_after')::numeric,
    v_calc->>'status_before', v_calc->>'status_after', null, null, jsonb_build_object('origin', 'historical_formal_close', 'run', p_run), p_now);
  perform public.order_payments_log(p_account, p_order, v_payment, 'historical_reconciled', p_actor, a.actor_name, v_balance, 'confirmed', 'confirmed',
    (v_calc->>'paid_before')::numeric, (v_calc->>'paid_after')::numeric, (v_calc->>'balance_before')::numeric, (v_calc->>'balance_after')::numeric,
    v_calc->>'status_before', v_calc->>'status_after', null, 'historical_formal_close', jsonb_build_object('paid_at', 'unknown', 'run', p_run, 'closed_at', v->>'closed_at'), p_now);

  v_outcome := 'reconciled';
  insert into public.fin08_reconciliation_items (run_id, account_id, order_id, outcome, payment_id, amount, before_image) values (p_run, p_account, p_order, v_outcome, v_payment, v_balance, v);
  return jsonb_build_object('ok', true, 'changed', true, 'outcome', v_outcome, 'payment_id', v_payment, 'amount', v_balance::text);
end;
$f$;

-- ---------- a collection date verified later ----------
create or replace function public.fin08_record_historical_paid_date(p_account uuid, p_actor uuid, p_payment uuid, p_paid_at timestamptz, p_evidence uuid, p_note text, p_now timestamptz default clock_timestamp())
returns jsonb language plpgsql security definer set search_path = public as $f$
declare
  a record;
  pm public.order_payments%rowtype;
  v_note text := nullif(btrim(p_note), '');
begin
  select * into a from public.order_payments_actor(p_account, p_actor);
  if a.actor_role <> 'supervisor' then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_paid_at is null or not isfinite(p_paid_at) or p_paid_at > p_now + interval '1 day' or (v_note is not null and char_length(v_note) > 300) then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  select * into pm from public.order_payments x where x.id = p_payment and x.account_id = p_account;
  if not found then raise exception 'forbidden' using errcode = '42501'; end if;
  perform public.order_payments_lock(pm.order_id);
  select * into pm from public.order_payments x where x.id = p_payment and x.account_id = p_account for update;
  if pm.source <> 'historical_formal_close' or pm.paid_at_precision <> 'unknown' or pm.status <> 'confirmed' then return jsonb_build_object('ok', false, 'reason', 'not_historical'); end if;
  if exists (select 1 from public.order_payment_historical_dates d where d.payment_id = p_payment) then return jsonb_build_object('ok', true, 'changed', false); end if;
  if p_evidence is not null and not public.order_payments_check_evidence(p_account, pm.order_id, p_evidence) then return jsonb_build_object('ok', false, 'reason', 'invalid_evidence'); end if;
  insert into public.order_payment_historical_dates (account_id, order_id, payment_id, paid_at, evidence_document_id, note, verified_by, verified_by_name, verified_at)
  values (p_account, pm.order_id, p_payment, p_paid_at, p_evidence, v_note, p_actor, a.actor_name, p_now);
  perform public.order_payments_log(p_account, pm.order_id, p_payment, 'historical_paid_date_recorded', p_actor, a.actor_name, pm.amount, 'confirmed', 'confirmed', null, null, null, null, null, null,
    p_evidence, null, jsonb_build_object('paid_at', p_paid_at), p_now);
  return jsonb_build_object('ok', true, 'changed', true);
end;
$f$;

-- ---------- privileges: service_role only ----------
do $g$
declare fn text;
begin
  foreach fn in array array[
    'fin08_historical_facts(uuid,uuid)',
    'fin08_open_reconciliation_run(uuid,uuid,text,text,timestamptz,text)',
    'fin08_close_reconciliation_run(uuid,uuid,uuid)',
    'fin08_reconcile_historical_order(uuid,uuid,uuid,uuid,timestamptz,text,text,timestamptz)',
    'fin08_record_historical_paid_date(uuid,uuid,uuid,timestamptz,uuid,text,timestamptz)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', fn);
    execute format('grant execute on function public.%s to service_role', fn);
  end loop;
end
$g$;
