#!/usr/bin/env bash
# Fase 3 · F3-05B.6: real races between INDEPENDENT PostgreSQL sessions for associate_order_document and the cancellation of the TARGET and of the SOURCE order, two CROSSED
# associations (the deadlock check), and a document moved by someone else between the first read and the locks. Each race must really overlap (session B seen waiting on a
# lock); the final state is asserted. NO call to Meta exists here. Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud.
set -euo pipefail

fail() { echo "ASSOCIATE_VOUCHER_CANCELLED_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c5e000-0000-4000-8000-000000000001"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','av-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_payment_settings (account_id, order_payments_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE)"

new_id() { cat /proc/sys/kernel/random/uuid; }

order_row() { # order key
  q "INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$1','$account','AV race','900000000','Prod',1,10,'Lima','Seller','Seller','AV-RACE-$2','held')"
}
# a voucher still pending association (order NULL) or already attached by hand to an order
voucher() { # id key [order]
  if [[ -n "${3:-}" ]]; then
    q "INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
         VALUES ('$1','$account','$3','voucher','pending_review','manual','AV-v-$2','account-$account/orders/x/vouchers/$1/v.pdf','v.pdf','application/pdf',10,encode(sha256(convert_to('av-$2','UTF8')),'hex'),'upload','$sup')"
  else
    q "INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
         VALUES ('$1','$account',NULL,'voucher','pending_review','pending','AV-v-$2','account-$account/vouchers/$1/v.pdf','v.pdf','application/pdf',10,encode(sha256(convert_to('av-$2','UTF8')),'hex'),'upload','$sup')"
  fi
}

assoc_sql() { echo "SELECT public.associate_order_document('$account','$sup','$1','$2','manual','[]'::jsonb)::text"; }
cancel_sql() { echo "SELECT public.cancel_order_confirmation('$account','$sup','$1','race',FALSE)::text"; }
where_is() { q "SELECT COALESCE(order_id::text, 'none') FROM public.order_documents WHERE id='$1'"; }
cancelled() { q "SELECT count(*) FROM public.order_cancellations WHERE order_id='$1'"; }

# race NAME SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock; both must end without a SQL error (a deadlock is an error).
race() {
  local name="$1" a="$2" b="$3" waited=0
  PGAPPNAME="av_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='av_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="av_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='av_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored (a deadlock would show here)"
  [[ "$waited" == "1" ]] || fail "$name: session B did not overlap with A, the race was not exercised"
  echo "PASS $name: overlapped (B was seen waiting) and both sessions ended"
}

# a field of the first line one session printed
fieldp() { q "SELECT (\$j\$$(head -n1 "$tmp/$1")\$j\$::jsonb) #>> '{$2}'"; }
expect() { [[ "$2" == "$3" ]] || fail "$1: got [$2] expected [$3]"; echo "PASS $1"; }

# 1. the cancellation of the TARGET first, the association after: refused, the voucher stays loose
t="$(new_id)"; v="$(new_id)"; order_row "$t" t1; voucher "$v" v1
race cancel_target_then_associate "$(cancel_sql "$t")" "$(assoc_sql "$v" "$t")"
expect "the cancellation is applied" "$(fieldp a changed)" "true"
expect "the association waited and was refused" "$(fieldp b reason)" "order_cancelled"
expect "the voucher is still loose" "$(where_is "$v")" "none"

# 2. the association first, the cancellation of the target after: the voucher is on the order, then the order is cancelled
t="$(new_id)"; v="$(new_id)"; order_row "$t" t2; voucher "$v" v2
race associate_then_cancel_target "$(assoc_sql "$v" "$t")" "$(cancel_sql "$t")"
expect "the association is applied" "$(fieldp a changed)" "true"
expect "the cancellation waited and was applied" "$(fieldp b changed)" "true"
expect "the voucher is on the order, which is cancelled" "$(where_is "$v")/$(cancelled "$t")" "$t/1"

# 3. the cancellation of the SOURCE first, the move after: refused, the voucher stays on the cancelled order
s="$(new_id)"; t="$(new_id)"; v="$(new_id)"; order_row "$s" s3; order_row "$t" t3; voucher "$v" v3 "$s"
race cancel_source_then_move "$(cancel_sql "$s")" "$(assoc_sql "$v" "$t")"
expect "the cancellation is applied" "$(fieldp a changed)" "true"
expect "the move waited and was refused" "$(fieldp b reason)" "order_cancelled"
expect "the voucher stays on the cancelled order" "$(where_is "$v")" "$s"

# 4. the move first, the cancellation of the source after: the voucher is on the target, the source (now empty) is cancelled
s="$(new_id)"; t="$(new_id)"; v="$(new_id)"; order_row "$s" s4; order_row "$t" t4; voucher "$v" v4 "$s"
race move_then_cancel_source "$(assoc_sql "$v" "$t")" "$(cancel_sql "$s")"
expect "the move is applied" "$(fieldp a changed)" "true"
expect "the cancellation waited and was applied" "$(fieldp b changed)" "true"
expect "the voucher is on the target; the source is cancelled" "$(where_is "$v")/$(cancelled "$s")" "$t/1"

# 5. two CROSSED associations (X -> Y and Y -> X): same locks, same order, no deadlock
x="$(new_id)"; y="$(new_id)"; v1="$(new_id)"; v2="$(new_id)"; order_row "$x" x5; order_row "$y" y5; voucher "$v1" v5a "$x"; voucher "$v2" v5b "$y"
race crossed_associations "$(assoc_sql "$v1" "$y")" "$(assoc_sql "$v2" "$x")"
expect "the first move is applied" "$(fieldp a changed)" "true"
expect "the crossed move waited and was applied" "$(fieldp b changed)" "true"
expect "each voucher is on the other order" "$(where_is "$v1")/$(where_is "$v2")" "$y/$x"

# 6. the SAME voucher moved by two requests at once: the second finds it moved after its locks and answers stale
s="$(new_id)"; t1="$(new_id)"; t2="$(new_id)"; v="$(new_id)"; order_row "$s" s6; order_row "$t1" t6a; order_row "$t2" t6b; voucher "$v" v6 "$s"
race same_voucher_two_targets "$(assoc_sql "$v" "$t1")" "$(assoc_sql "$v" "$t2")"
expect "the first move is applied" "$(fieldp a changed)" "true"
expect "the second one answers stale" "$(fieldp b reason)" "stale"
expect "the voucher is on the first target only" "$(where_is "$v")" "$t1"

# 7. a LOOSE voucher associated to two orders at once: one wins, the other is stale
t1="$(new_id)"; t2="$(new_id)"; v="$(new_id)"; order_row "$t1" t7a; order_row "$t2" t7b; voucher "$v" v7
race loose_voucher_two_targets "$(assoc_sql "$v" "$t1")" "$(assoc_sql "$v" "$t2")"
expect "the first association is applied" "$(fieldp a changed)" "true"
expect "the second one answers stale" "$(fieldp b reason)" "stale"
expect "the voucher is on the first target only" "$(where_is "$v")" "$t1"

echo "ASSOCIATE_VOUCHER_CANCELLED_CONCURRENCY=PASS"
