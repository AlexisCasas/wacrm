#!/usr/bin/env bash
# Fase 3 · migration order against the CURRENT production line (disposable GitHub Actions database only; synthetic data).
# f3-migration-order-probe.sh describes production as of 759305fb. Since then production received 20261223..20261230, CPU-01/02,
# and files that live only in other branches. This probe rebuilds that set (each file checked against the checksum recorded when
# it was applied; since 09/12 that includes the Shalom-VR files 20270115*, which are in production), then adds the 25 Phase 3 files and verifies:
#   1. they apply on top of production (as `postgres`; a file needing `supabase_admin` is reported);
#   2. they change nothing the production line changed after the Olva line, and drop no production object;
#   3. production-then-F3 and F3-then-production give the same schema (order independence), with and without the pending PR migration;
#   4. each function F3 redefines ends up as in a clean replay of the repository;
#   5. F3 and production-line SQL suites pass on the result.
# The repository is only read: the common base is replayed from a temporary Supabase project directory. Nothing is deleted
# (the runner is ephemeral). Never point this at a VPS, a restored backup or Supabase Cloud.
set -euo pipefail

fail() { echo "F3_PROD_LINE_PROBE=FAIL ($1)" >&2; exit 1; }
[[ "${GITHUB_ACTIONS:-}" == "true" ]] || fail "GitHub Actions only"
command -v psql >/dev/null 2>&1 || fail "psql missing"
repo="$PWD"
mig=supabase/migrations
work="$(mktemp -d)"
mkdir -p "$work/base/supabase/migrations" "$work/full/supabase/migrations" "$work/prod" "$work/pending" "$work/f3" "$work/out"

CPU=3382e29a7fe1cef41d4eda08110916847a93d1a0
ADAPT=fa5a10b49c3c4b6d9ff5679f8ac5d8881047510a
PARITY=b928b20b3c9b93c7f68786ae6370bc9ad7b28e46

# ---- production line after the Olva migrations, in the order it was applied: "sha256 revision path" (revision "-" = this checkout) --------
overlay="79dc281fc0969cfa7020e531e186813db20cda058f3d45ac6b084244d4b26cdc - $mig/20261223000000_shalom_prioritize_due_tracking.sql
f83072c8fc76877b199a175b63fb5209b5f8a9cfd452705af8922f0b77d77f56 - $mig/20261223000001_commercial_payment_pending.sql
def664c33941293a5ff22bad0a876a22cbab79788c7e74973805eb5d47f00515 - $mig/20261223000002_inbox_confirmed_dni_exact_index.sql
796c9b6402d1f58e424a941eb1e254c39571f2a713226fe6b03f75591c78fa52 - $mig/20261223000003_manual_packaging_evidence.sql
adffc0cc8b749b1c4560863899a539f953f7250c400f7f5e5cde6fd768c8a43f $CPU scripts/qa/cpu-baseline/overlay/20261224000002_shalom_historical_silent_initial.sql
cd2bc36587fe3578d5fb8e8f5d7cb993f7aeda5b30c1b33b79ee370851f7e15f - $mig/20261224000000_manual_receipt_withdrawal.sql
477ccf510abe4217fb760cefca9e7ea8bdbc6ba7e33a35b65c021fa3c5c61b44 - $mig/20261224000001_manual_packaging_restart.sql
763b5edf06761b0b24db50f0c3ae7369770cdaba100d6bbab1dfe167b5a12b6f $CPU scripts/qa/cpu-baseline/overlay/20261225000000_customer_template_isolation.sql
4750235fe6176ec05bbb660dcea00ce9fea0357afa594de6ec16a248c71f9aeb $CPU ops/cpu01-cpu02/migrations/20261226000001_cpu01_inbox_order_states_early_filter.sql
c5b1f3c6d7931508b19142cd45a0ecadd9d5574758e3d4de84b1c85ae7cd74ac $CPU ops/cpu01-cpu02/migrations/20261226000002_cpu02_conversations_select_cached_context.sql
474bd7f955d7ef6d748ef62dff51bf794071c8137a5e215a513e14913d55f2ed - $mig/20261226000000_quick_reply_payment_marker.sql
e74526a2e7cdb8d1493898837375233168ea2459b7f8d22218c4081b6d8416ae - $mig/20261226000001_payment_pending_owner_admin_visibility.sql
3bcc11fda05a92b603702c15eed0891502ea29603142bbd05ad7d7d78a3f8f85 - $mig/20261227000000_shalom_voucher_direct_ready.sql
4b4e0903f4dd4f317c6565a142a0261e8348ae5b03ccc1bae334f78f99c39927 - $mig/20261228000000_manual_receipt_supervisor_resolution.sql
44f35ab7536660bd6b6531fce8255dd361f176f5e827ef4163ba15aa09d5f0b0 $ADAPT $mig/20261229000000_order_admin_closure.sql
91d4676b0d02f8524ddec9a127713e470d4d9cb360bf2cada436093c3db6dd7a - $mig/20261230000000_customer_template_voucher_direct_grants.sql
b58ae5644548f9a83ff494e580037ee5efa097ef8e798e5b90fdb55786308ae8 - $mig/20261230000001_customer_template_reconcile.sql
dea6140df89921a2dc98f6191612bc9306e79105ee45b0d5b60d7b833b8883bc - $mig/20261231000001_shalom_voucher_direct_hardening.sql
34fe0890f2b663d5ffc85f63b5d2180da32ad525c692c9d91763203abb2366a9 - $mig/20261231000000_manual_packaging_confirm_without_whatsapp.sql
160296e55dbb9e2c43ff3e596055319dcb2a23e8c081a2935692939998ca1538 - $mig/20261231000002_olva_receipt_meta_delivery_guard.sql
6a7b47fb5ac1a135ba7eb3266d3675fb4d21c9131af05c9c9956faea19e57f39 - $mig/20270115000000_shalom_voucher_replacement_staging.sql
1bf5d297b203f30c197af878d478d4fd47a533360cfdd06bb0bad255b62caf38 - $mig/20270115000001_shalom_voucher_replacement_review.sql
57d9baee2b61370134b676a1f161ffa46be886e1969c605c68dca3345ed799ca - $mig/20270115000002_shalom_voucher_replacement_activation.sql
9b3871c10ca88f3ac6685bf2ba4c62b7efcee2f79ab6cf9d4417abb2238bd1bb - $mig/20270115000003_shalom_voucher_destination_approval.sql
d28e05ac77e34913eb1d6468a9afc79f0649ccb243acd950aece377405918c8f - $mig/20270115000004_shalom_voucher_send_race_guard.sql
28072ba3fd75b0c47878b755faa8c08d732454f7066c273549b8d61d80b58f0d - $mig/20270115000005_shalom_voucher_vr_audit_cascade_destination_length.sql
200abfcc4940acabba39a518f4cd07c67a448ffe7c4e93e6b55bdd724cd35768 - $mig/20270115000006_shalom_voucher_vr_keep_reviewed_dni.sql
0a8a1a6ee495f4373aa29134e784b079ca4ffa371dfaa553dbb2ded8167c6dd7 - $mig/20270115000007_shalom_voucher_vr_recipient_dni.sql
68e23eb999efa2702325aa43f03589a8edb3ca8fefd5b87ed2b94651afe69f1f - $mig/20270115000008_shalom_voucher_vr_payment_evidence_history.sql
e0d301a88e3b3a2e1f4ff5bf4104807434a7201d2639023b247e86ac038f9518 - $mig/20270115000009_shalom_voucher_vr_financial_evidence_scope.sql
9cebf2058340969dc7f7093b979fd233e5da9b2fb6d003862121cd4e6bd93b43 - $mig/20270115000010_shalom_voucher_vr_correct_payment_alias.sql"

n=0
while read -r sum rev path; do
  n=$((n + 1)); dest="$work/prod/$(printf '%02d' "$n")_$(basename "$path")"
  if [[ "$rev" == "-" ]]; then cp "$path" "$dest"; else git show "$rev:$path" >"$dest" || fail "cannot read $rev:$path"; fi
  got="$(sha256sum "$dest" | cut -d' ' -f1)"
  [[ "$got" == "$sum" ]] || fail "checksum of $(basename "$path") differs from the applied record"
done <<<"$overlay"
echo "PRODUCTION_OVERLAY=$n files, checksums match the applied records"

# Not in production yet (another draft PR).
git show "$PARITY:$mig/20261231000010_shalom_historical_exclude_admin_closed.sql" >"$work/pending/20261231000010_parity_305.sql"
git show "$CPU:scripts/qa/cpu-baseline/overlay/ownership.sql" >"$work/ownership.sql"

f3_files="$(ls "$mig" | awk -F_ '($1 >= "20261208000000" && $1 <= "20261218999999") || ($1 >= "20270101000000" && $1 <= "20270112999999")')"
[[ "$(wc -l <<<"$f3_files")" == "25" ]] || fail "expected 25 Phase 3 migrations, found $(wc -l <<<"$f3_files")"
for f in $f3_files; do cp "$mig/$f" "$work/f3/$f"; done

# The common base (everything up to the Olva line, without Phase 3) as its own Supabase project directory.
# auto_expose_new_tables: default table grants, as in production and in every other release QA of this repository.
for p in base full; do
  cp supabase/config.toml "$work/$p/supabase/config.toml"
  printf '\n[api]\nauto_expose_new_tables = true\n' >>"$work/$p/supabase/config.toml"
done
cp "$mig"/*.sql "$work/full/supabase/migrations/"
for f in $(ls "$mig"); do
  v="${f%%_*}"
  if [[ "$v" > "20261222999999" ]] || grep -qxF "$f" <<<"$f3_files"; then continue; fi
  cp "$mig/$f" "$work/base/supabase/migrations/$f"
done

url_for() {
  local u
  u="$(supabase status -o env | awk -F= '$1 == "DB_URL" { gsub(/"/, "", $2); print $2 }')"
  [[ "$u" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"
  if [[ "${1:-postgres}" != postgres ]]; then u="${u/postgresql:\/\/postgres:/postgresql:\/\/$1:}"; fi
  printf '%s' "$u"
}
reset_db() { # project directory
  supabase db reset --local --no-seed --workdir "$1" >"$work/out/reset.log" 2>&1 || { tail -30 "$work/out/reset.log" >&2; fail "db reset failed"; }
}

needs_admin=""
apply() { # file: as postgres in one transaction; fall back to supabase_admin only for an ownership refusal, and record it
  local f="$1" log="$work/out/apply.log" single=(--single-transaction)
  if grep -qiE '^[[:space:]]*(begin|commit)[[:space:]]*;' "$f" || grep -qi 'concurrently' "$f"; then single=(); fi
  if psql "$(url_for)" -X -q -v ON_ERROR_STOP=1 "${single[@]}" -f "$f" >"$log" 2>&1; then return 0; fi
  if grep -qE 'must be owner|permission denied' "$log"; then
    psql "$(url_for supabase_admin)" -X -q -v ON_ERROR_STOP=1 "${single[@]}" -f "$f" >"$log" 2>&1 || { tail -20 "$log" >&2; fail "apply $(basename "$f") as supabase_admin"; }
    needs_admin="$needs_admin $(basename "$f")"
    return 0
  fi
  tail -20 "$log" >&2; fail "apply $(basename "$f")"
}
apply_prod() { for f in "$work"/prod/*.sql; do apply "$f"; done; }
apply_f3() { for f in "$work"/f3/*.sql; do apply "$f"; done; }
apply_pending() { for f in "$work"/pending/*.sql; do apply "$f"; done; }
own() { psql "$(url_for supabase_admin)" -X -q -v ON_ERROR_STOP=1 -f "$work/ownership.sql" >"$work/out/own.log" 2>&1 || { tail -20 "$work/out/own.log" >&2; fail "reference ownership"; }; }

# One line per catalog object: "key<TAB>definition". Owners are left out so that definitions compare across build orders.
cat >"$work/fp.sql" <<'SQL'
select 'function:' || n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as k,
       md5(pg_get_functiondef(p.oid)) || ' acl=' || coalesce((select string_agg(x, ',' order by x) from (select case when a.grantee = 0 then 'public' else a.grantee::regrole::text end x from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee <> p.proowner and a.grantee::regrole::text not in ('postgres','supabase_admin')) s), '')
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.prokind = 'f'
union all
select 'column:' || table_name || '.' || column_name, data_type || ' ' || is_nullable || ' ' || coalesce(column_default, '')
  from information_schema.columns where table_schema = 'public'
union all
select 'constraint:' || c.conrelid::regclass::text || '.' || c.conname, pg_get_constraintdef(c.oid) || ' valid=' || c.convalidated
  from pg_constraint c join pg_namespace n on n.oid = c.connamespace where n.nspname = 'public'
union all
select 'index:' || indexname, indexdef from pg_indexes where schemaname = 'public'
union all
select 'trigger:' || t.tgrelid::regclass::text || '.' || t.tgname, pg_get_triggerdef(t.oid) || ' enabled=' || t.tgenabled::text
  from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace where not t.tgisinternal and n.nspname in ('public', 'auth', 'storage')
union all
select 'policy:' || schemaname || '.' || tablename || '.' || policyname, cmd || ' ' || roles::text || ' using=' || coalesce(qual, '') || ' check=' || coalesce(with_check, '')
  from pg_policies where schemaname in ('public', 'storage')
union all
select 'grant:' || table_name || ':' || grantee, string_agg(privilege_type, ',' order by privilege_type)
  from information_schema.role_table_grants where table_schema = 'public' and grantee in ('anon', 'authenticated', 'service_role') group by table_name, grantee
union all
select 'rls:' || c.relname, c.relrowsecurity::text || ' ' || c.relforcerowsecurity::text
  from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relkind = 'r'
union all
select 'view:' || viewname, md5(definition) from pg_views where schemaname = 'public'
order by 1
SQL
# psql -c takes one string; newlines inside definitions are flattened so that one object stays on one line.
fingerprint() {
  psql "$(url_for)" -X -qAt -F $'\t' -R $'\x1e' -v ON_ERROR_STOP=1 -f "$work/fp.sql" | tr '\n' ' ' | tr '\036' '\n' >"$1"
  [[ -s "$1" ]] || fail "empty fingerprint"
}

f3_tests="logistics-incidents-test logistics-detection-base-test logistics-detection-hardening-test shalom-no-pickup-test shalom-pickup-advisor-test shalom-pickup-notices-test late-cancellation-test recovery-candidates-test manual-delivery-cancelled-test cancelled-dispatch-voucher-test record-sent-after-cancel-test associate-voucher-cancelled-test non-pickup-tracking-test order-cancellation-refunds-test non-pickup-prod-line-coexistence-test non-pickup-day-boundaries-test advance-decisions-test non-pickup-units-test logistics-policy-detection-test logistics-engine-runner-test late-cancellation-decisions-test late-cancellation-execution-test non-pickup-unit-lines-test"
line_tests="order-logistics-test commercial-payment-pending-test payment-pending-visibility-test manual-receipt-resolution-test quick-reply-payment-marker-test other-carriers-manual-flow-test manual-corrections-test"
# Some suites build fixtures by disabling a trigger, which only the table owner may do. Production tables are owned by supabase_admin, so
# exactly that refusal is retried as supabase_admin (same file, same assertions) and listed.
ran_as_admin=""
run_test() {
  local log="$work/out/$2-$1.log"
  if psql "$(url_for)" -X -v ON_ERROR_STOP=1 -f "$repo/supabase/ci/$1.sql" >"$log" 2>&1; then return 0; fi
  grep -q 'must be owner of table' "$log" || return 1
  ran_as_admin="$ran_as_admin $2:$1"
  psql "$(url_for supabase_admin)" -X -v ON_ERROR_STOP=1 -f "$repo/supabase/ci/$1.sql" >"$log" 2>&1
}

supabase db start --workdir "$work/base" >"$work/out/start.log" 2>&1 || { tail -20 "$work/out/start.log" >&2; fail "db start failed"; }

# ---- production, then Phase 3 ---------------------------------------------------------------------------------------------------------
reset_db "$work/base"; fingerprint "$work/B.tsv"
apply_prod; own; fingerprint "$work/P.tsv"
needs_admin_prod="$needs_admin"; needs_admin=""
line_ok=""; line_baseline_fail=""
for t in $line_tests; do if run_test "$t" P; then line_ok="$line_ok $t"; else line_baseline_fail="$line_baseline_fail $t"; fi; done
apply_f3; fingerprint "$work/PF.tsv"
f3_needs_admin="${needs_admin# }"
echo "PHASE3_APPLIED_ON_PRODUCTION_LINE=25 needing_supabase_admin=[$f3_needs_admin] (production line itself: [${needs_admin_prod# }])"

failed=""
for t in $f3_tests; do
  if run_test "$t" PF; then echo "F3_SUITE_PASS $t"; else echo "F3_SUITE_FAIL $t"; grep -m3 -E 'ERROR:|CONTEXT:' "$work/out/PF-$t.log" || true; failed="$failed $t"; fi
done
for t in $line_ok; do
  if run_test "$t" PF; then echo "LINE_SUITE_PASS_AFTER_F3 $t"; else echo "LINE_SUITE_REGRESSED $t"; grep -m3 -E 'ERROR:|CONTEXT:' "$work/out/PF-$t.log" || true; failed="$failed $t"; fi
done
echo "LINE_SUITES_ALREADY_FAILING_BEFORE_F3=[${line_baseline_fail# }]"
echo "SUITES_RUN_AS_TABLE_OWNER=[${ran_as_admin# }]"
for t in $line_baseline_fail; do echo "  baseline reason $t: $(grep -m1 -E 'ERROR:|FATAL:' "$work/out/P-$t.log" | cut -c1-200)"; done

# ---- Phase 3, then production (what a rebuild in version order does) ---------------------------------------------------------------------
reset_db "$work/base"; apply_f3; apply_prod; own; fingerprint "$work/FP.tsv"

# ---- pending PR migration in both orders ----------------------------------------------------------------------------------------------
reset_db "$work/base"; apply_prod; own; apply_pending; apply_f3; fingerprint "$work/PXF.tsv"
reset_db "$work/base"; apply_prod; own; apply_f3; apply_pending; fingerprint "$work/PFX.tsv"

# ---- clean replay of the repository ------------------------------------------------------------------------------------------------------
reset_db "$work/full"; fingerprint "$work/C.tsv"

python3 - "$work" <<'PY'
import sys
w = sys.argv[1]
def load(n): return dict(l.rstrip('\n').split('\t', 1) for l in open(f'{w}/{n}.tsv') if '\t' in l)
B, P, PF, FP, PXF, PFX, C = (load(n) for n in ('B', 'P', 'PF', 'FP', 'PXF', 'PFX', 'C'))
line_touched = {k for k in B.keys() | P.keys() if B.get(k) != P.get(k)}
f3_changed = {k for k in P if k in PF and P[k] != PF[k]}
f3_dropped = {k for k in P if k not in PF}
f3_added = set(PF) - set(P)
bad = []
print(f'OBJECTS production={len(P)} line_changed_since_olva={len(line_touched)} f3_added={len(f3_added)} f3_changed={len(f3_changed)} f3_dropped={len(f3_dropped)}')
for k in sorted(f3_changed): print('  F3_CHANGES', k)
for k in sorted(f3_dropped): print('  F3_DROPS', k)
if line_touched & f3_changed: bad.append(f'F3 overwrites production-line objects: {sorted(line_touched & f3_changed)}')
if f3_dropped: bad.append('F3 drops production objects')
def diff(a, b, label):
    d = sorted(k for k in a.keys() | b.keys() if a.get(k) != b.get(k))
    print(f'{label}={"identical" if not d else str(len(d)) + " differences"}')
    for k in d[:40]: print('   ', k)
    if d: bad.append(label)
diff(PF, FP, 'ORDER_PRODUCTION_FIRST_vs_F3_FIRST')
diff(PXF, PFX, 'ORDER_PENDING_PR_BEFORE_vs_AFTER_F3')
stale = sorted(k for k in f3_changed if k.startswith('function:') and PF[k] != C.get(k))
print(f'F3_REDEFINED_FUNCTIONS_vs_CLEAN_REPLAY={"identical" if not stale else stale}')
if stale: bad.append('redefined functions differ from the clean replay')
drift = sorted(k for k in P if P.get(k) != C.get(k) and k not in f3_changed)
print(f'INFO production objects that a clean repository replay builds differently={len(drift)}')
for k in drift: print('    ', k)
if bad: sys.exit('F3_PROD_LINE_PROBE=FAIL ' + '; '.join(bad))
PY

[[ -z "$failed" ]] || fail "suites:$failed"
echo "F3_PROD_LINE_PROBE=PASS needing_supabase_admin=[$f3_needs_admin]"
