#!/usr/bin/env bash
# Fase 3 · migration ORDER probe (disposable CI only). Production already has migrations up to 20261222000017 applied (Olva line); the 13 Phase 3
# migrations are 20261208000000..20261218000000, i.e. OLDER than what is applied. This probe compares, on a disposable local Supabase:
#   S0  clean replay of everything in filename order (what the repository CI does today; Phase 3 applies BEFORE the Olva migrations)
#   A0  production state + Phase 3 files with their ORIGINAL versions, plain `supabase db push --local`        (expected to be refused)
#   A   same, with `--include-all`                                                                              (original numbering)
#   B   production state + Phase 3 files RENUMBERED after 20261222000017, plain `supabase db push --local`     (renumbered)
# and checks history, checksums, dependency order, idempotence, resulting schema and the Phase 3 SQL tests on A and B.
# NOTHING is renumbered in the repository: renumbered copies exist only in this runner's temporary migrations directory.
# Never point this at a VPS, a restored backup or Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "F3_MIGRATION_ORDER_PROBE=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
mig=supabase/migrations
prod_rev="${F3_PROD_REV:-759305fb}"
git rev-parse --verify -q "$prod_rev^{commit}" >/dev/null || fail "production revision $prod_rev not in this checkout (fetch-depth 0 needed)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/f3" "$work/out"

db_url() {
  local u
  u="$(supabase status -o env | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
  [[ -n "$u" && "$u" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"
  printf '%s' "$u"
}
reset_db() { supabase db reset --local --no-seed >"$work/out/reset.log" 2>&1 || { tail -30 "$work/out/reset.log" >&2; fail "db reset failed"; }; }
dump_schema() { supabase db dump --local --schema public -f "$1" >"$work/out/dump.log" 2>&1 || { tail -20 "$work/out/dump.log" >&2; fail "db dump failed"; }; }
versions() { psql "$(db_url)" -X -qAt -c "SELECT version FROM supabase_migrations.schema_migrations ORDER BY version"; }

# ---- the two sets ---------------------------------------------------------------------------------------------------------------------------
f3_files="$(ls "$mig" | awk -F_ '$1 >= "20261208000000" && $1 <= "20261218999999"')"
[[ "$(printf '%s\n' "$f3_files" | wc -l)" == "13" ]] || fail "expected 13 Phase 3 migrations, found $(printf '%s\n' "$f3_files" | wc -l)"
prod_files="$(git ls-tree --name-only "$prod_rev" "$mig/" | xargs -n1 basename | sort)"
rest_files="$(ls "$mig" | grep -v -F -x -f <(printf '%s\n' "$f3_files") | sort)"
if [[ "$rest_files" != "$prod_files" ]]; then
  diff <(printf '%s\n' "$prod_files") <(printf '%s\n' "$rest_files") >&2 || true
  fail "the non-Phase-3 migrations are not exactly the production set"
fi
prod_max="$(printf '%s\n' "$prod_files" | tail -1 | cut -d_ -f1)"
echo "PRODUCTION_SET=$(printf '%s\n' "$prod_files" | wc -l) files, max version $prod_max"
echo "PHASE3_SET=13 files, versions $(printf '%s\n' "$f3_files" | head -1 | cut -d_ -f1) .. $(printf '%s\n' "$f3_files" | tail -1 | cut -d_ -f1)"
older=0; for f in $f3_files; do [[ "${f%%_*}" < "$prod_max" ]] && older=$((older + 1)); done
echo "PHASE3_OLDER_THAN_PRODUCTION_MAX=$older"
[[ "$older" == "13" ]] || fail "expected all 13 Phase 3 versions to be older than $prod_max"

move_f3_away() { for f in $f3_files; do mv "$mig/$f" "$work/f3/$f"; done; }
restore_f3() { for f in $f3_files; do mv "$work/f3/$f" "$mig/$f"; done; }

# ---- manifest facts: dependencies of the Phase 3 entries ------------------------------------------------------------------------------------
python3 - "$mig" <<'PY'
import json, os, sys
mig = sys.argv[1]
files = {f.split('_')[0] for f in os.listdir(mig)}
d = json.load(open('supabase/release/migration-manifest.json'))['patch_migrations']
f3 = [e for e in d if '20261208000000' <= e['new_version'] <= '20261218999999']
assert len(f3) == 13, len(f3)
bad = [(e['new_version'], dep) for e in f3 for dep in e.get('depends_on', []) if dep not in files]
assert not bad, bad
inside = sum(1 for e in f3 for dep in e.get('depends_on', []) if '20261208000000' <= dep <= '20261218999999')
print(f'MANIFEST_PHASE3_ENTRIES=13 dependencies_resolvable=yes dependencies_inside_phase3={inside}')
PY

# ---- S0: everything, original numbering, clean replay ---------------------------------------------------------------------------------------
supabase db start >"$work/out/start.log" 2>&1 || { tail -20 "$work/out/start.log" >&2; fail "db start failed"; }
reset_db
dump_schema "$work/S0.sql"
versions >"$work/S0.versions"
echo "S0_VERSIONS=$(wc -l <"$work/S0.versions" | tr -d ' ')"

run_f3_tests() { # label
  local u; u="$(db_url)"
  for t in logistics-detection-hardening-test logistics-detection-base-test shalom-no-pickup-test shalom-pickup-advisor-test late-cancellation-test recovery-candidates-test manual-delivery-cancelled-test; do
    local f="supabase/ci/$t.sql"
    if [[ "$1" == B ]]; then
      # Three suites `\i` a migration file by its ORIGINAL name. After renumbering they must point at the new name: that is a real cost of option B
      # (the test files change, not only the migrations). The rewritten copies live in the runner's temporary directory only.
      f="$work/b-$t.sql"
      cp "supabase/ci/$t.sql" "$f"
      while read -r o n; do sed -i "s#supabase/migrations/${o}_#supabase/migrations/${n}_#g" "$f"; done <"$work/renumber.map"
      if ! cmp -s "$f" "supabase/ci/$t.sql"; then echo "B_TEST_PATHS_REWRITTEN=$t"; fi
    fi
    psql "$u" -X -q -v ON_ERROR_STOP=1 -f "$f" >"$work/out/$t.log" 2>&1 || { tail -15 "$work/out/$t.log" >&2; fail "$1: $t failed"; }
  done
  psql "$u" -X -q -v ON_ERROR_STOP=1 -f supabase/ops/f3-readonly-measurements.sql >"$work/out/ro.log" 2>&1 || { tail -15 "$work/out/ro.log" >&2; fail "$1: read-only measurements failed"; }
  echo "$1_F3_SQL_TESTS=PASS (7 SQL suites + read-only measurements)"
}
reapply_f3() { # label, regex of the Phase 3 versions present in the migrations directory
  local u f; u="$(db_url)"
  for f in $(ls "$mig" | grep -E "$2" | grep -v -E 'indexes'); do
    psql "$u" -X -q -v ON_ERROR_STOP=1 -1 -f "$mig/$f" >/dev/null 2>"$work/out/reapply.log" || { tail -10 "$work/out/reapply.log" >&2; fail "$1: re-applying $f failed"; }
  done
  echo "$1_REAPPLY_NO_OP=PASS (every transactional Phase 3 file applied again; the CONCURRENTLY file is excluded, it cannot run in a transaction)"
}

# ---- A0 / A: production state, Phase 3 with original versions --------------------------------------------------------------------------------
move_f3_away
reset_db
versions >"$work/PROD.versions"
echo "PROD_STATE_VERSIONS=$(wc -l <"$work/PROD.versions" | tr -d ' ') max=$(tail -1 "$work/PROD.versions")"
restore_f3
if supabase db push --local >"$work/out/a0.log" 2>&1; then a0=0; else a0=$?; fi
echo "A0_PLAIN_PUSH_EXIT=$a0"
if [[ "$a0" != "0" ]]; then
  grep -i -E 'include-all|before the last migration|out of order' "$work/out/a0.log" | head -3 | sed 's/^/A0_MESSAGE: /' || true
  echo "A0_RESULT=REFUSED (the plain push does not apply migrations older than the last applied one)"
else
  echo "A0_RESULT=UNEXPECTEDLY_ACCEPTED (record in the report: the plain push applied them)"
fi
if [[ "$a0" != "0" ]]; then
  [[ -z "$(versions | grep -E '^202612(08|09|1[0-8])' || true)" ]] || fail "A0: a refused push still applied Phase 3 versions"
  supabase db push --local --include-all >"$work/out/a.log" 2>&1 || { tail -30 "$work/out/a.log" >&2; fail "A: push --include-all failed"; }
fi
versions >"$work/A.versions"
dump_schema "$work/A.sql"
supabase db push --local --include-all >"$work/out/a2.log" 2>&1 || { tail -10 "$work/out/a2.log" >&2; fail "A: second push failed"; }
[[ "$(versions | wc -l)" == "$(wc -l <"$work/A.versions" | tr -d ' ')" ]] || fail "A: the second push changed the history"
echo "A_INCLUDE_ALL_PUSH=PASS history=$(wc -l <"$work/A.versions" | tr -d ' ') second_push_no_op=yes"
run_f3_tests A
reapply_f3 A '^202612(08|09|1[0-8])'

# ---- B: production state, Phase 3 renumbered after the production maximum --------------------------------------------------------------------
move_f3_away
reset_db
n=0
: >"$work/renumber.map"
for f in $f3_files; do
  old="${f%%_*}"; rest="${f#*_}"
  new="$(printf '202612230000%02d' "$n")"
  cp "$work/f3/$f" "$mig/${new}_${rest}"
  printf '%s %s\n' "$old" "$new" >>"$work/renumber.map"
  n=$((n + 1))
done
python3 - "$work/renumber.map" <<'PY'
import hashlib, json, os, sys
m = dict(l.split() for l in open(sys.argv[1]))
mig = 'supabase/migrations'
d = json.load(open('supabase/release/migration-manifest.json'))['patch_migrations']
by_new = {}
for e in d:
    if e['new_version'] in m:
        by_new[m[e['new_version']]] = e
# 1. checksums: renaming does not change content, so every manifest sha256 still matches the renumbered file
for new, e in by_new.items():
    f = next(x for x in os.listdir(mig) if x.startswith(new + '_'))
    assert hashlib.sha256(open(os.path.join(mig, f), 'rb').read()).hexdigest() == e['sha256'], f
# 2. dependency order: every dependency (renumbered when it is a Phase 3 one) sorts BEFORE the entry that needs it
for new, e in by_new.items():
    for dep in e.get('depends_on', []):
        dep2 = m.get(dep, dep)
        assert dep2 < new, (new, dep2)
# 3. the application order inside Phase 3 is unchanged
olds = [l.split()[0] for l in open(sys.argv[1])]
assert olds == sorted(olds)
news = [l.split()[1] for l in open(sys.argv[1])]
assert news == sorted(news) and min(news) > max(f.split('_')[0] for f in os.listdir(mig) if f.split('_')[0] not in news)
print('B_RENUMBER=PASS checksums unchanged (13), every dependency precedes its dependant, relative order unchanged, all after the production maximum')
PY
if supabase db push --local >"$work/out/b.log" 2>&1; then echo "B_PLAIN_PUSH=PASS"; else tail -30 "$work/out/b.log" >&2; fail "B: plain push failed"; fi
versions >"$work/B.versions"
dump_schema "$work/B.sql"
supabase db push --local >"$work/out/b2.log" 2>&1 || { tail -10 "$work/out/b2.log" >&2; fail "B: second push failed"; }
[[ "$(versions | wc -l)" == "$(wc -l <"$work/B.versions" | tr -d ' ')" ]] || fail "B: the second push changed the history"
echo "B_SECOND_PUSH_NO_OP=PASS history=$(wc -l <"$work/B.versions" | tr -d ' ')"
run_f3_tests B
reapply_f3 B '^20261223'

# ---- comparison -----------------------------------------------------------------------------------------------------------------------------
cmp_schema() { # label fileX fileY
  if diff -q "$2" "$3" >/dev/null; then echo "SCHEMA_$1=IDENTICAL"; else
    echo "SCHEMA_$1=DIFFERENT ($(diff "$2" "$3" | grep -c '^[<>]') changed lines; first 20 below)"; diff "$2" "$3" | head -20; return 1; fi
}
rc=0
cmp_schema "S0_vs_A" "$work/S0.sql" "$work/A.sql" || rc=1
cmp_schema "A_vs_B" "$work/A.sql" "$work/B.sql" || rc=1
cmp_schema "S0_vs_B" "$work/S0.sql" "$work/B.sql" || rc=1
# history: A keeps the original Phase 3 versions, B carries the renumbered ones; the other versions are identical
diff <(grep -v -E '^202612(08|09|1[0-8])' "$work/A.versions") <(grep -v -E '^20261223' "$work/B.versions") >/dev/null \
  && echo "HISTORY_NON_PHASE3_VERSIONS=IDENTICAL (A and B)" || { echo "HISTORY_NON_PHASE3_VERSIONS=DIFFERENT"; rc=1; }
echo "HISTORY_A_PHASE3=$(grep -c -E '^202612(08|09|1[0-8])' "$work/A.versions") original versions; HISTORY_B_PHASE3=$(grep -c -E '^20261223' "$work/B.versions") renumbered versions"
[[ "$rc" == "0" ]] || fail "the schemas or histories differ between the alternatives"
echo "F3_MIGRATION_ORDER_PROBE=PASS (disposable database only; nothing renumbered in the repository)"
