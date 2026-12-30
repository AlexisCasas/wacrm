#!/usr/bin/env bash
# Apply -> compare -> rollback -> compare -> apply again, on a disposable Supabase that does NOT have the migration yet.
# Argument 1: directory holding the migration. Synthetic data only.
set -euo pipefail
held="$1"; out=qa-results; mkdir -p "$out"
name=20270304000000_shalom_voucher_replacement_logistics_direct
M="$held/$name.sql"; R="supabase/rollback/${name}_rollback.sql"
case "$QA_DB_URL" in *@127.0.0.1:*) ;; *) echo 'Expected loopback database' >&2; exit 1;; esac
admin="${QA_DB_URL/\/\/postgres:/\/\/supabase_admin:}"
q() { psql "$admin" -X -q -v ON_ERROR_STOP=1 "$@"; }
step() { echo "$1|PASS" | tee -a "$out/steps.txt"; }

# committed synthetic rows, so "no data is altered" compares something real
{ cat scripts/qa/shalom-vr/fixture.sql; for s in plain reviewed activated_same; do echo "SELECT count(*) FROM pg_temp.vr_fixture('mig-$s','$s');"; done; } | q -f - >/dev/null

functions() { q -At -c "select p.oid::regprocedure::text||' owner='||pg_get_userbyid(p.proowner)||' acl='||coalesce(p.proacl::text,'-')||E'\n'||pg_get_functiondef(p.oid) from pg_proc p where p.pronamespace='public'::regnamespace and p.prokind='f' order by p.oid::regprocedure::text"; }
catalog() { q -At -c "
  select 'col '||table_name||'.'||column_name||' '||data_type||' '||coalesce(column_default,'') from information_schema.columns where table_schema='public'
  union all select 'con '||conrelid::regclass||' '||conname||' '||pg_get_constraintdef(oid) from pg_constraint where connamespace='public'::regnamespace
  union all select 'idx '||indexdef from pg_indexes where schemaname='public'
  union all select 'pol '||tablename||' '||policyname||' '||coalesce(qual,'')||' '||coalesce(with_check,'') from pg_policies where schemaname='public'
  union all select 'trg '||pg_get_triggerdef(t.oid) from pg_trigger t join pg_class c on c.oid=t.tgrelid where c.relnamespace='public'::regnamespace and not t.tgisinternal
  union all select 'acl '||relname||' '||coalesce(relacl::text,'-') from pg_class where relnamespace='public'::regnamespace
  order by 1"; }
data() { for t in $(q -At -c "select quote_ident(tablename) from pg_tables where schemaname='public' order by 1"); do
  q -At -c "select '$t '||count(*)||' '||md5(coalesce(string_agg(x::text,',' order by x::text),'')) from public.$t x"; done; }
snap() { functions > "$out/$1.functions"; catalog > "$out/$1.catalog"; data > "$out/$1.data"; q -At -f scripts/qa/voucher-logistics/matrix.sql > "$out/$1.matrix"; }

snap before
q -1 -f "$M" >/dev/null; step "migration applies"
snap after
diff "$out/before.data" "$out/after.data"; step "migration changes no data"
diff "$out/before.catalog" "$out/after.catalog"; step "migration changes no table, column, constraint, index, policy, trigger or grant"
diff <(grep ' owner=' "$out/before.functions") <(grep ' owner=' "$out/after.functions"); step "function owners and EXECUTE grants unchanged"
changed="$(python3 -I - "$out/before.functions" "$out/after.functions" <<'PY'
import re,sys
def load(p):
    blocks={}; key=None
    for line in open(p):
        m=re.match(r'^(\S.*?) owner=', line)
        if m: key=m.group(1); blocks[key]=''
        elif key: blocks[key]+=line
    return blocks
a,b=load(sys.argv[1]),load(sys.argv[2])
print(' '.join(sorted(k.split('(')[0] for k in set(a)|set(b) if a.get(k)!=b.get(k))))
PY
)"
echo "changed functions: $changed" | tee "$out/changed.txt"
[[ "$changed" == "activate_shalom_voucher_replacement review_shalom_voucher_replacement stage_shalom_voucher_replacement" ]]; step "exactly three functions change"
diff "$out/before.matrix" "$out/after.matrix" > "$out/matrix.diff" || true
cat "$out/after.matrix"; cat "$out/matrix.diff"
[[ "$(grep -c '^>' "$out/matrix.diff")" == 1 ]] && grep -qx '< ready_voucher_direct|logistics|supervisor_required' "$out/matrix.diff" && grep -qx '> ready_voucher_direct|logistics|allowed' "$out/matrix.diff"; step "only Logistics on a processed voucher_direct order gains permission"

suites() { for f in supabase/ci/shalom-voucher-replacement-staging.sql supabase/ci/shalom-voucher-replacement-direct-ready.sql scripts/qa/shalom-vr/cascade.sql scripts/qa/shalom-vr/qa02.sql scripts/qa/shalom-vr/qa03.sql scripts/qa/shalom-vr/qa03-audit.sql; do
  psql "$QA_DB_URL" -X -q -v ON_ERROR_STOP=1 -f "$f" >>"$out/sql.log" 2>&1 || { tail -30 "$out/sql.log"; echo "$f|FAIL ($1)" | tee -a "$out/steps.txt"; return 1; }
  step "$f ($1)"; done; }
logistics() { psql "$QA_DB_URL" -X -q -v ON_ERROR_STOP=1 -f supabase/ci/shalom-voucher-replacement-logistics.sql >>"$out/sql.log" 2>&1; }
suites "with migration"
logistics || { tail -30 "$out/sql.log"; exit 1; }; step "logistics suite passes with migration"

data > "$out/pre-rollback.data"
q -f "$R" >/dev/null; step "rollback applies"
snap rolledback
diff "$out/before.functions" "$out/rolledback.functions"; step "rollback restores every function byte for byte"
diff "$out/before.catalog" "$out/rolledback.catalog"; diff "$out/pre-rollback.data" "$out/rolledback.data"; step "rollback changes no schema or data"
diff "$out/before.matrix" "$out/rolledback.matrix"; step "rollback restores the permission matrix"
suites "after rollback"
if logistics; then echo "logistics suite must fail after rollback|FAIL" | tee -a "$out/steps.txt"; exit 1; fi; step "logistics suite is refused after rollback"

q -1 -f "$M" >/dev/null; logistics; step "re-apply works"
cp "$M" "supabase/migrations/$name.sql"
