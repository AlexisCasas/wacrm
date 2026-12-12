#!/usr/bin/env bash
# VRQ-11 / VRQ-18 with TWO INDEPENDENT database sessions. Session A holds its transaction open; session B must WAIT and then see A's outcome.
set -euo pipefail
cd "$(dirname "$0")"
db="$(cd ../../.. && bash scripts/qa/voucher-drafts/db-url.sh)"
q() { psql "$db" -X -v ON_ERROR_STOP=1 -qAt "$@"; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
results="${QA_RESULTS:-$tmp/results.txt}"
fail=0

fixture() { # fixture <tag> -> sets acc sup ord doc cand conv lv sv (committed data)
  IFS='|' read -r acc sup ord doc cand conv < <(printf '\\i fixture.sql\nSELECT * FROM pg_temp.vr_fixture(%s,%s);\n' "'$1'" "'reviewed'" | q)
  lv="$(q -c "SELECT version FROM public.order_logistics WHERE order_id='$ord'")"
  sv="$(q -c "SELECT coalesce(identifier_version::text,'NULL') FROM public.order_shipments WHERE order_id='$ord'")"; sv="${sv:-NULL}"
}
activate_sql() { printf "SELECT public.activate_shalom_voucher_replacement('%s','%s','%s','%s',2,%s,%s)::text;" "$acc" "$sup" "$ord" "$cand" "$lv" "$sv"; }
claim_sql() { printf "SELECT public.begin_order_customer_template('%s','%s','%s','%s')::text;" "$acc" "$sup" "$ord" "$1"; }
race() { # race <sqlA> <sqlB>: B starts 1s after A while A keeps its transaction open 4s
  psql "$db" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" 2>&1 <<SQL &
BEGIN; $1 SELECT pg_sleep(4); COMMIT;
SQL
  local a=$!
  sleep 1
  local t0 t1
  t0=$(date +%s%N); psql "$db" -X -qAt -c "$2" >"$tmp/b" 2>&1 || true; t1=$(date +%s%N)
  wait "$a" || true
  waited=$(( (t1 - t0) / 1000000 ))
}
check() { # check <id> <description> <test...>
  local id="$1" what="$2"; shift 2
  if "$@"; then echo "$id|PASS|$what (B waited ${waited} ms)" | tee -a "$results"
  else echo "$id|FAIL|$what (B waited ${waited} ms)" | tee -a "$results"; echo "--- A"; cat "$tmp/a"; echo "--- B"; cat "$tmp/b"; fail=1; fi
}
count() { q -c "$1"; }

for kind in voucher summary; do
  q -c "SELECT 1" >/dev/null
  fixture "claim-first-$kind"
  [[ "$kind" == summary ]] && q -c "UPDATE public.order_logistics_settings SET summary_template_name='qa_summary', summary_template_language='es' WHERE account_id='$acc'"
  race "$(claim_sql "$kind")" "$(activate_sql)"
  check VRQ-18 "$kind claim commits first: activation waits and refuses (message_in_flight)" \
    bash -c "grep -q message_in_flight '$tmp/b' && [ $waited -ge 1500 ] && [ \"$(count "SELECT voucher_document_id='$doc' FROM public.order_logistics WHERE order_id='$ord'")\" = t ]"

  fixture "activate-first-$kind"
  [[ "$kind" == summary ]] && q -c "UPDATE public.order_logistics_settings SET summary_template_name='qa_summary', summary_template_language='es' WHERE account_id='$acc'"
  race "$(activate_sql)" "$(claim_sql "$kind")"
  check VRQ-18 "activation commits first: the stale V1 $kind claim waits and is rejected" \
    bash -c "grep -q stale_customer_voucher '$tmp/b' && [ $waited -ge 1500 ] && [ \"$(count "SELECT count(*) FROM public.order_customer_template_dispatches WHERE order_id='$ord'")\" = 0 ]"
done

fixture "retry-stale"
q -c "INSERT INTO public.order_customer_template_dispatches(account_id,order_id,voucher_document_id,kind,status,conversation_id,template_name,template_language,actor_user_id,error_code,finished_at)
      VALUES('$acc','$ord','$doc','voucher','failed','$conv','qa_voucher','es','$sup','send_failed',now())"
race "$(activate_sql)" "UPDATE public.order_customer_template_dispatches SET status='claimed', finished_at=NULL, error_code=NULL WHERE order_id='$ord' AND voucher_document_id='$doc';"
check VRQ-18 "a retry that re-claims a failed V1 row after V2 is rejected" bash -c "grep -q stale_customer_voucher '$tmp/b' && [ $waited -ge 1500 ]"

fixture "double-activate"
race "$(activate_sql)" "$(activate_sql)"
check VRQ-11 "two sessions activate the same candidate: one activation, the second is a no-op replay" \
  bash -c "grep -q '\"changed\": true' '$tmp/a' && grep -q '\"changed\": false' '$tmp/b' && [ $waited -ge 1500 ] && [ \"$(count "SELECT count(*) FROM public.order_voucher_replacement_activations WHERE order_id='$ord'")\" = 1 ]"

fixture "withdraw-race"
race "$(activate_sql)" "SELECT public.withdraw_shalom_voucher_replacement('$acc','$sup','$ord','$cand',2)::text;"
check VRQ-11 "withdraw racing an activation waits and is refused (candidate_closed)" bash -c "grep -q candidate_closed '$tmp/b' && [ $waited -ge 1500 ]"

fixture "review-race"
race "SELECT public.review_shalom_voucher_replacement('$acc','$sup','$ord','$cand','55667788','NEW1','Lima','12345678',2)::text;" "$(activate_sql)"
check VRQ-11 "activation with the version read before a concurrent re-review is refused (stale)" bash -c "grep -q '\"stale\"' '$tmp/b' && [ $waited -ge 1500 ]"

# ---- VR-12: payment evidence against a concurrent replacement (the activation holds the Payments lock of the order)
pay_fixture() { fixture "$1"; q -c "UPDATE public.order_payment_settings SET activated_at='2020-01-01',balance_trusted_since='2000-01-01' WHERE account_id='$acc';
  INSERT INTO public.order_financials(order_id,account_id) VALUES('$ord','$acc') ON CONFLICT DO NOTHING;"; }
register_sql() { printf "SELECT public.register_order_payment('%s','%s','%s','%s','4','advance','Yape',NULL,now(),'%s',NULL)::text;" "$acc" "$sup" "$ord" "$1" "$2"; }
correct_sql() { printf "SELECT public.correct_order_payment('%s','%s','%s',2,'ajuste concurrente','%s','%s','advance','Yape',NULL,'2026-01-02',%s,NULL)::text;" "$acc" "$sup" "$pay" "$1" "$2" "'$doc'"; }
historical() { pay_fixture "$1"; q -c "$(register_sql "h-$ord" "$doc")" >/dev/null; pay="$(q -c "SELECT id FROM public.order_payments WHERE order_id='$ord'")"
  q -c "SELECT public.confirm_order_payment('$acc','$sup','$pay',1)" >/dev/null; q -c "$(activate_sql)" >/dev/null; }
live() { count "SELECT count(*)||'/'||coalesce(sum(amount),0)::numeric(12,2) FROM public.order_payments WHERE order_id='$ord' AND status IN ('recorded','confirmed')"; }

pay_fixture "pay-activate-first"
race "$(activate_sql)" "$(register_sql "n-$ord" "$doc")"
check F-01 "replacement commits first: a new payment citing V1 waits and is rejected" bash -c "grep -q invalid_evidence '$tmp/b' && [ $waited -ge 1500 ] && [ $(live) = 0/0.00 ]"
pay_fixture "pay-activate-first-v2"
race "$(activate_sql)" "$(register_sql "n-$ord" "$cand")"
check F-02 "a new payment citing V2 while it is being activated is rejected" bash -c "grep -q invalid_evidence '$tmp/b' && [ $waited -ge 1500 ] && [ $(live) = 0/0.00 ]"
pay_fixture "pay-register-first"
race "$(register_sql "n-$ord" "$doc")" "$(activate_sql)"
check F-03 "payment citing V1 commits first: the replacement waits, succeeds and the payment keeps V1" \
  bash -c "grep -q '\"changed\": true' '$tmp/b' && [ $waited -ge 1500 ] && [ $(live) = 1/4.00 ]"
historical "pay-two-corrections"
race "$(correct_sql "c1-$ord" 5)" "$(correct_sql "c2-$ord" 6)"
check F-03 "two corrections of the historical payment: one applies, the other is stale" bash -c "grep -q '\"stale\"' '$tmp/b' && [ $waited -ge 1500 ] && [ $(live) = 1/5.00 ]"
historical "pay-double-click"
race "$(correct_sql "c1-$ord" 5)" "$(correct_sql "c1-$ord" 5)"
check F-03 "double click on the same correction: one applies, the second is a replay" bash -c "grep -q '\"changed\": false' '$tmp/b' && [ $waited -ge 1500 ] && [ $(live) = 1/5.00 ]"
historical "pay-reuse-during-correction"
race "$(correct_sql "c1-$ord" 5)" "$(register_sql "n-$ord" "$doc")"
check F-04 "a new payment trying to take V1 during its correction is rejected" bash -c "grep -q invalid_evidence '$tmp/b' && [ $waited -ge 1500 ] && [ $(live) = 1/5.00 ]"

exit "$fail"
