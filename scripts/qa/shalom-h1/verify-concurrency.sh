#!/usr/bin/env bash
set -euo pipefail

# WACRM-SHALOM-H1: INDEPENDENT database sessions race. Local disposable Supabase ONLY (db-url.sh refuses anything else). Synthetic data only.
#   A: validate vs validate of the SAME voucher            -> one shipment, one registration event (QA08)
#   B: two orders validated at once with the SAME guide    -> exactly one shipment, the other one recorded as guide_in_use (QA08 / QA15)
#   C: validate vs cancel                                  -> a cancelled order never keeps an active shipment, whoever wins
#   D: two reconciliation runs at once                     -> every order registered exactly once
#   F: manual correction vs validation of the same guide   -> one single holder (OBS03)
# Then the operator script itself: dry run (READ ONLY transactions) -> apply -> dry run, as evidence of the historical reconciliation.
# A third session holds an advisory lock as a starting gate so both racers hit the database at the same instant.
cd "$(dirname "$0")/../../.."
db_url="$(bash scripts/qa/voucher-drafts/db-url.sh)"
rounds="${ROUNDS:-10}"
q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt "$@"; }
tmp="$(mktemp -d)"
user="e1000000-0000-4000-8000-000000000001"
cleanup() { q -c "DELETE FROM public.accounts WHERE owner_user_id = '$user'; DELETE FROM auth.users WHERE id = '$user';" >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT

q <<SQL
INSERT INTO auth.users (id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
VALUES ('$user','authenticated','authenticated','h1-race@example.invalid','',now(),'{}'::jsonb,'{}'::jsonb,now(),now());
UPDATE public.profiles SET operational_role='supervisor', account_role='owner' WHERE user_id='$user';
INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled, multiproduct_enabled)
  SELECT account_id, TRUE, TRUE, TRUE FROM public.profiles WHERE user_id='$user'
  ON CONFLICT (account_id) DO UPDATE SET confirm_enabled=TRUE, logistics_mvp_enabled=TRUE;
INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled, shalom_auto_register_from_voucher)
  SELECT account_id, TRUE, TRUE FROM public.profiles WHERE user_id='$user'
  ON CONFLICT (account_id) DO UPDATE SET shalom_tracking_enabled=TRUE, shalom_auto_register_from_voucher=TRUE;
INSERT INTO public.order_payment_settings (account_id, order_payments_enabled)
  SELECT account_id, TRUE FROM public.profiles WHERE user_id='$user'
  ON CONFLICT (account_id) DO UPDATE SET order_payments_enabled=TRUE;
SQL
account="$(q -c "SELECT account_id FROM public.profiles WHERE user_id='$user'")"
[[ -n "$account" ]] || { echo "SHALOM_H1_CONCURRENCY=FAIL (no fixture)" >&2; exit 1; }

# prints "<order> <doc>": a fresh order with one voucher waiting for review
new_voucher() {
  local order doc
  order="$(uuidgen)"; doc="$(uuidgen)"
  q -c "INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
        VALUES ('$order','$account','H1 race','900000001','Prod',1,10,'Lima','Seller','Seller','h1-$order','held');" >/dev/null
  q -c "SELECT (public.register_order_document('$account','$user','$doc','$order',NULL,'h1-key-$doc','account-$account/orders/$order/vouchers/$doc/v.pdf','v.pdf','application/pdf',1000,encode(sha256(convert_to('$doc','UTF8')),'hex'),FALSE))->>'ok'" | grep -q '^true$' || { echo "SHALOM_H1_CONCURRENCY=FAIL (voucher)" >&2; exit 1; }
  printf '%s %s' "$order" "$doc"
}
validate_sql() { printf "SELECT public.review_order_document('%s','%s','%s','validate',NULL,'{\"shalom_number\":\"%s\",\"shalom_code\":\"RC01\"}'::jsonb)::text" "$account" "$user" "$1" "$2"; }

race() { # race <sqlA> <sqlB> -> writes $tmp/a and $tmp/b (errors included)
  psql "$db_url" -X -qAt -c "SELECT pg_advisory_lock(535353); SELECT pg_sleep(1.2);" >/dev/null &
  local gate=$!
  sleep 0.4
  psql "$db_url" -X -qAt -c "SELECT pg_advisory_lock_shared(535353)" -c "$1" >"$tmp/a" 2>&1 &
  local pa=$!
  psql "$db_url" -X -qAt -c "SELECT pg_advisory_lock_shared(535353)" -c "$2" >"$tmp/b" 2>&1 &
  local pb=$!
  wait "$gate" || true; wait "$pa" || true; wait "$pb" || true
}

fail=0
check() { if [[ "$2" == "$3" ]]; then echo "PASS $1"; else echo "FAIL $1: got [$2] expected [$3]"; cat "$tmp/a" "$tmp/b"; fail=1; fi; }
ships() { q -c "SELECT count(*) FROM public.order_shipments WHERE order_id IN ($1)"; }
evs() { q -c "SELECT count(*) FROM public.order_shipment_events WHERE order_id IN ($1) AND event_type='$2'"; }
base=$((40000000 + (RANDOM % 1000) * 1000)); n=0
num() { n=$((n + 1)); NUM=$((base + n)); }

for i in $(seq 1 "$rounds"); do
  read -r o d <<<"$(new_voucher)"; num
  race "$(validate_sql "$d" "$NUM")" "$(validate_sql "$d" "$NUM")"
  check "A$i same voucher twice: one shipment" "$(ships "'$o'")" "1"
  check "A$i same voucher twice: one registration event" "$(evs "'$o'" shipment_registered)" "1"
  check "A$i same voucher twice: no error" "$(cat "$tmp/a" "$tmp/b" | grep -c ERROR || true)" "0"

  read -r o1 d1 <<<"$(new_voucher)"; read -r o2 d2 <<<"$(new_voucher)"; num
  race "$(validate_sql "$d1" "$NUM")" "$(validate_sql "$d2" "$NUM")"
  check "B$i same guide on two orders: exactly one shipment" "$(ships "'$o1','$o2'")" "1"
  check "B$i same guide on two orders: the other is recorded" "$(q -c "SELECT count(*) FROM public.order_shipment_events WHERE order_id IN ('$o1','$o2') AND event_type='auto_registration_skipped' AND detail->>'reason'='guide_in_use'")" "1"
  check "B$i same guide on two orders: no error" "$(cat "$tmp/a" "$tmp/b" | grep -c ERROR || true)" "0"

  read -r o d <<<"$(new_voucher)"; num
  race "$(validate_sql "$d" "$NUM")" "SELECT public.cancel_order_confirmation('$account','$user','$o','race')::text"
  check "C$i validate vs cancel: the order is cancelled" "$(q -c "SELECT count(*) FROM public.order_cancellations WHERE order_id='$o'")" "1"
  check "C$i validate vs cancel: no active shipment survives" "$(q -c "SELECT count(*) FROM public.order_shipments WHERE order_id='$o' AND tracking_state<>'stopped'")" "0"
  check "C$i validate vs cancel: no deadlock" "$(cat "$tmp/a" "$tmp/b" | grep -c 'deadlock' || true)" "0"

  read -r o1 d1 <<<"$(new_voucher)"; num; q -c "$(validate_sql "$d1" "$NUM")" >/dev/null
  read -r o2 d2 <<<"$(new_voucher)"; num
  race "SELECT public.correct_order_shipment_identifier('$account','$user','$o1','$NUM','RC01')::text" "$(validate_sql "$d2" "$NUM")"
  check "F$i manual correction vs validation of the same guide: held by exactly one order" "$(q -c "SELECT count(*) FROM public.order_shipments WHERE account_id='$account' AND tracking_number='$NUM'")" "1"
  check "F$i manual vs automatic: no deadlock" "$(cat "$tmp/a" "$tmp/b" | grep -c 'deadlock' || true)" "0"
done

# historical data: vouchers validated while the switch was OFF
q -c "UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher=FALSE WHERE account_id='$account'" >/dev/null
hist=()
for i in 1 2 3 4 5; do read -r o d <<<"$(new_voucher)"; num; q -c "$(validate_sql "$d" "$NUM")" >/dev/null; q -c "SELECT public.start_order_packaging('$account','$user','$o')" >/dev/null; hist+=("'$o'"); done
list="$(IFS=,; echo "${hist[*]}")"
q -c "UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher=TRUE WHERE account_id='$account'" >/dev/null

out="${EVIDENCE_DIR:-$tmp}"; mkdir -p "$out"
echo "--- reconciliation: dry run"
DATABASE_URL="$db_url" bash scripts/ops/shalom-h1/reconcile.sh --account "$account" --actor "$user" --batch 4 --out "$out/1-dryrun.jsonl"
check "E dry run wrote nothing" "$(ships "$list")" "0"
check "E dry run found the five historical orders eligible" "$(tail -1 "$out/1-dryrun.jsonl" | jq -r '.counts.eligible_register')" "5"

rec="SELECT public.reconcile_shalom_voucher_shipments('$account','$user',TRUE,100)::text"
race "$rec" "$rec"
check "D concurrent reconciliations: five shipments" "$(ships "$list")" "5"
check "D concurrent reconciliations: five registration events" "$(evs "$list" shipment_registered)" "5"

echo "--- reconciliation: apply (nothing left) and dry run afterwards"
DATABASE_URL="$db_url" bash scripts/ops/shalom-h1/reconcile.sh --account "$account" --actor "$user" --apply --batch 4 --out "$out/2-apply.jsonl"
DATABASE_URL="$db_url" bash scripts/ops/shalom-h1/reconcile.sh --account "$account" --actor "$user" --batch 4 --out "$out/3-dryrun-after.jsonl"
check "E nothing eligible afterwards" "$(tail -1 "$out/3-dryrun-after.jsonl" | jq -r '.counts.eligible_register // 0')" "0"
check "E no provider query was ever made" "$(q -c "SELECT count(*) FROM public.order_shipment_polls WHERE account_id='$account'")" "0"

if [[ $fail -eq 0 ]]; then echo "SHALOM_H1_CONCURRENCY=PASS"; else echo "SHALOM_H1_CONCURRENCY=FAIL"; exit 1; fi
