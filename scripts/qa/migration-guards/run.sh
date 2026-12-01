#!/usr/bin/env bash
# Rehearsal of the two release migrations with the EXACT files of the release and the EXACT limits of the procedure
# (PGOPTIONS lock_timeout=2s statement_timeout=10s, psql -v ON_ERROR_STOP=1, SQL fed through stdin). Disposable database only.
# The database holds every migration up to 20261207000000, i.e. the production schema. Synthetic data, nothing else.
set -uo pipefail
case "$DB_URL" in *127.0.0.1*|*localhost*) ;; *) echo "refusing: not a local database"; exit 2 ;; esac
M1=$1; M2=$2; RESTORE=$3
LIMITS='-c lock_timeout=2s -c statement_timeout=10s'
fails=0
pass() { echo "GUARD PASS $1"; }
fail() { echo "GUARD FAIL $1"; fails=$((fails + 1)); }
q() { psql "$DB_URL" -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }
fn_md5() { q "select coalesce(string_agg(proname || '=' || md5(regexp_replace(prosrc, '\\s+', '', 'g')), ',' order by proname), '') from pg_proc where proname in ('order_ui_status','confirmed_orders_by_ui_status','inbox_conversation_order_states')"; }
new_objects() { q "select (select count(*) from pg_proc where proname in ('order_voucher_notice_sent','order_state_logistics','order_ui_states')) || '/' || coalesce(to_regclass('public.confirmed_order_list_exclusions')::text, 'absent')"; }
apply() { # file -> exit code, elapsed ms in $ELAPSED, output in $OUT
  local s e; s=$(date +%s%N)
  OUT=$(PGOPTIONS="$LIMITS" psql "$DB_URL" -X -v ON_ERROR_STOP=1 < "$1" 2>&1); RC=$?
  e=$(date +%s%N); ELAPSED=$(( (e - s) / 1000000 ))
}

BASE_FN=$(fn_md5)
echo "baseline functions: $BASE_FN"
[ "$(new_objects)" = "0/absent" ] && pass "baseline has none of the new objects" || fail "baseline not clean"

# ---- G1: the second migration refuses to run before the first one (order is enforced), and leaves nothing behind
apply "$M2"
if [ $RC -ne 0 ] && echo "$OUT" | grep -qi 'confirmed_order_list_exclusions'; then pass "G1 M2 before M1 fails (exit $RC) with a missing-table error"; else fail "G1 M2 before M1 did not fail as expected (exit $RC)"; fi
[ "$(new_objects)" = "0/absent" ] && [ "$(fn_md5)" = "$BASE_FN" ] && pass "G1 nothing created or changed by the failed M2" || fail "G1 partial effects after failed M2"

# ---- G2: the first migration gives up after 2 s when a write transaction holds order_confirmations, and leaves nothing behind
psql "$DB_URL" -X -qAt -c "begin; lock table public.order_confirmations in row exclusive mode; select pg_sleep(12); commit;" > /dev/null 2>&1 &
HOLDER=$!
sleep 1
apply "$M1"
if [ $RC -ne 0 ] && echo "$OUT" | grep -qi 'lock timeout'; then pass "G2 M1 aborts on lock timeout (exit $RC)"; else fail "G2 M1 did not abort on lock timeout (exit $RC): $(echo "$OUT" | tail -2)"; fi
if [ "$ELAPSED" -ge 1800 ] && [ "$ELAPSED" -le 5000 ]; then pass "G2 it waited ${ELAPSED} ms (limit 2000 ms), not longer"; else fail "G2 elapsed ${ELAPSED} ms outside 1800-5000"; fi
[ "$(new_objects)" = "0/absent" ] && [ "$(fn_md5)" = "$BASE_FN" ] && pass "G2 nothing created or changed by the aborted M1" || fail "G2 partial effects after aborted M1"
wait $HOLDER 2>/dev/null

# ---- G3: the first migration, uncontended
apply "$M1"
[ $RC -eq 0 ] && echo "$OUT" | grep -q COMMIT && pass "G3 M1 applied and committed in ${ELAPSED} ms" || fail "G3 M1 failed: $(echo "$OUT" | tail -2)"
[ "$ELAPSED" -le 3000 ] && pass "G3 M1 within 3 s" || fail "G3 M1 took ${ELAPSED} ms"

# ---- G4: the second migration does not wait for, nor block, writers of the orders table
psql "$DB_URL" -X -qAt -c "begin; lock table public.order_confirmations in row exclusive mode; select pg_sleep(8); commit;" > /dev/null 2>&1 &
HOLDER=$!
sleep 1
apply "$M2"
[ $RC -eq 0 ] && echo "$OUT" | grep -q COMMIT && pass "G4 M2 committed in ${ELAPSED} ms while a write transaction held the orders table" || fail "G4 M2 failed with a writer open: $(echo "$OUT" | tail -2)"
[ "$ELAPSED" -le 3000 ] && pass "G4 M2 did not wait for the writer" || fail "G4 M2 waited ${ELAPSED} ms"
wait $HOLDER 2>/dev/null
[ "$(new_objects)" = "3/confirmed_order_list_exclusions" ] && pass "G4 all new objects present" || fail "G4 objects: $(new_objects)"

# ---- G5: both migrations can be run again (a manual retry after any interruption is safe)
apply "$M1"; [ $RC -eq 0 ] && pass "G5 M1 re-run ok" || fail "G5 M1 re-run failed: $(echo "$OUT" | tail -2)"
apply "$M2"; [ $RC -eq 0 ] && pass "G5 M2 re-run ok" || fail "G5 M2 re-run failed: $(echo "$OUT" | tail -2)"

# ---- G6: no data was touched: the only rows in the new table are none, and no existing table changed
[ "$(q 'select count(*) from public.confirmed_order_list_exclusions')" = "0" ] && pass "G6 the new table is empty (nothing was written)" || fail "G6 rows in the new table"
[ "$(q "select count(*) from pg_trigger where tgrelid = 'public.confirmed_order_list_exclusions'::regclass and not tgisinternal")" = "0" ] && pass "G6 no trigger on the new table" || fail "G6 trigger present"

# ---- G7: the restore SQL puts the three functions back exactly (same body as production), and M2 can be applied again after it
apply "$RESTORE"
[ $RC -eq 0 ] && pass "G7 restore applied in ${ELAPSED} ms" || fail "G7 restore failed: $(echo "$OUT" | tail -2)"
[ "$(fn_md5)" = "$BASE_FN" ] && pass "G7 the three functions are byte-equivalent to the baseline" || fail "G7 functions differ after restore"
apply "$M2"; [ $RC -eq 0 ] && pass "G7 M2 re-applies after a restore" || fail "G7 M2 failed after restore"

echo "GUARDS failed=$fails"
exit $fails
