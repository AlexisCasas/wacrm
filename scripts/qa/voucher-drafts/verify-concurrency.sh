#!/usr/bin/env bash
set -euo pipefail

# VOUCHER-DRAFTS-01: two INDEPENDENT database sessions race on ONE draft. Local disposable Supabase ONLY (refuses anything else). Synthetic data only.
#   round A: submit vs discard   -> exactly one wins (changed=true); the loser is refused with not_draft; the final state is the winner's; one audit event.
#   round B: submit vs submit    -> both ok, exactly one changed=true, exactly ONE submitted event (no duplicate).
#   round C: discard vs discard  -> both ok, exactly one changed=true, exactly ONE discarded event.
# A third session holds an advisory lock as a starting gate so both racers hit the database at the same instant.
db_url="$(bash "$(dirname "$0")/db-url.sh")"
rounds="${ROUNDS:-12}"
q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt "$@"; }
tmp="$(mktemp -d)"
user="d1000000-0000-4000-8000-000000000001"
cleanup() { q -c "DELETE FROM public.accounts WHERE owner_user_id = '$user'; DELETE FROM auth.users WHERE id = '$user';" >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT

q <<SQL
INSERT INTO auth.users (id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
VALUES ('$user','authenticated','authenticated','vd-race@example.invalid','',now(),'{}'::jsonb,'{}'::jsonb,now(),now());
UPDATE public.profiles SET operational_role='logistics', account_role='owner' WHERE user_id='$user';
INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled, multiproduct_enabled)
  SELECT account_id, TRUE, TRUE, TRUE FROM public.profiles WHERE user_id='$user'
  ON CONFLICT (account_id) DO UPDATE SET confirm_enabled=TRUE, logistics_mvp_enabled=TRUE;
SQL
account="$(q -c "SELECT account_id FROM public.profiles WHERE user_id='$user'")"
[[ -n "$account" ]] || { echo "VOUCHER_DRAFTS_CONCURRENCY=FAIL (no fixture)" >&2; exit 1; }

new_draft() { # prints the document id of a fresh draft on a fresh order
  local order doc
  order="$(uuidgen)"; doc="$(uuidgen)"
  q -c "INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
        VALUES ('$order','$account','VD race','900000001','Prod',1,10,'Lima','Seller','Seller','vd-$order','held');" >/dev/null
  q -c "SELECT (public.save_order_voucher_draft('$account','$user','$doc','$order','vd-key-$doc','account-$account/orders/$order/vouchers/$doc/v.pdf','v.pdf','application/pdf',1000,encode(sha256(convert_to('$doc','UTF8')),'hex'),FALSE))->>'ok'" | grep -q '^true$' || { echo "VOUCHER_DRAFTS_CONCURRENCY=FAIL (save)" >&2; exit 1; }
  printf '%s' "$doc"
}

race() { # race <fnA> <fnB> <doc> -> writes $tmp/a and $tmp/b
  local fa="$1" fb="$2" doc="$3"
  psql "$db_url" -X -qAt -c "SELECT pg_advisory_lock(424242); SELECT pg_sleep(1.2);" >/dev/null &
  local gate=$!
  sleep 0.4
  psql "$db_url" -X -qAt -c "SELECT pg_advisory_lock_shared(424242); SELECT public.$fa('$account','$user','$doc',NULL)::text;" 2>&1 | tail -1 >"$tmp/a" &
  local pa=$!
  psql "$db_url" -X -qAt -c "SELECT pg_advisory_lock_shared(424242); SELECT public.$fb('$account','$user','$doc',NULL)::text;" 2>&1 | tail -1 >"$tmp/b" &
  local pb=$!
  wait "$gate" "$pa" "$pb"
}

fail=0
check() { if [[ "$2" == "$3" ]]; then echo "PASS $1"; else echo "FAIL $1: got [$2] expected [$3]"; fail=1; fi; }
events() { q -c "SELECT COALESCE(string_agg(event_type, ',' ORDER BY created_at, id), '-') FROM public.order_logistics_events WHERE document_id='$1'"; }
changed() { grep -c '"changed": true' "$tmp/a" "$tmp/b" | awk -F: '{s+=$2} END {print s}'; }

for i in $(seq 1 "$rounds"); do
  doc="$(new_draft)"; race submit_order_voucher_draft discard_order_voucher_draft "$doc"
  st="$(q -c "SELECT status FROM public.order_documents WHERE id='$doc'")"
  ev="$(events "$doc")"
  check "A$i submit-vs-discard: exactly one winner" "$(changed)" "1"
  if [[ "$st" == "pending_review" ]]; then check "A$i submit won: audit" "$ev" "voucher_draft_saved,voucher_draft_submitted"; grep -q 'not_draft' "$tmp/a" "$tmp/b" || { echo "FAIL A$i loser not refused"; fail=1; }
  elif [[ "$st" == "discarded" ]]; then check "A$i discard won: audit" "$ev" "voucher_draft_saved,voucher_draft_discarded"; grep -q 'not_draft' "$tmp/a" "$tmp/b" || { echo "FAIL A$i loser not refused"; fail=1; }
  else echo "FAIL A$i unexpected final status [$st]"; fail=1; fi
done
for i in $(seq 1 "$rounds"); do
  doc="$(new_draft)"; race submit_order_voucher_draft submit_order_voucher_draft "$doc"
  check "B$i submit-vs-submit: one change" "$(changed)" "1"
  check "B$i submit-vs-submit: one event, no duplicate" "$(events "$doc")" "voucher_draft_saved,voucher_draft_submitted"
done
for i in $(seq 1 "$rounds"); do
  doc="$(new_draft)"; race discard_order_voucher_draft discard_order_voucher_draft "$doc"
  check "C$i discard-vs-discard: one change" "$(changed)" "1"
  check "C$i discard-vs-discard: one event" "$(events "$doc")" "voucher_draft_saved,voucher_draft_discarded"
done

if [[ "$fail" -ne 0 ]]; then echo "VOUCHER_DRAFTS_CONCURRENCY=FAIL"; exit 1; fi
echo "VOUCHER_DRAFTS_CONCURRENCY=PASS (rounds=$rounds x3)"
