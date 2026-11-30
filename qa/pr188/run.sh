#!/usr/bin/env bash
# Isolated stages: security -> services -> migrations (production-like, WITHOUT 20261207000000) -> app -> data -> scenarios.
source "$(dirname "$0")/guard.sh"
require_marker
[ -e "$QA_DIR/isolated" ] || die "firewall not installed"
cd "$GITHUB_WORKSPACE"
stage="${1:-}"
NEW_MIGRATION=supabase/migrations/20261207000000_confirmed_orders_visibility_cutoff.sql
pw="$(grep ^QA_PG_PASSWORD= "$QA_DIR/qa.env" | cut -d= -f2)"
psql_db() { compose exec -T -e PGPASSWORD="$pw" db psql -h localhost -d postgres -v ON_ERROR_STOP=1 -q "$@"; }
wait_for() { local i; for i in $(seq 1 60); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; die "timeout waiting: $*"; }
after() { [ -e "$QA_DIR/stage.$1" ] || die "stage $1 has not passed"; }
passed() { touch "$QA_DIR/stage.$stage"; echo "QA_STAGE_${stage^^}=PASS"; }
listener=""
start_listener() {
  local d
  d="$(mktemp -d)"
  python3 -I -m http.server 8999 --bind 0.0.0.0 --directory "$d" >/dev/null 2>&1 &
  listener=$!
  trap 'kill "$listener" 2>/dev/null || true' EXIT
  wait_for curl -sf -m 2 http://172.31.250.1:8999/
}
assert() { bash qa/pr188/assert-docker.sh "$@"; }
spec() {
  echo "=== scenarios: $1"
  compose exec -T -w /qa runner npx --no-install playwright test -c e2e/playwright.config.mjs "$1.spec" 2>&1 \
    | sed -E 's/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/[redacted]/g' | tee -a "$QA_DIR/raw/scenarios.log"
}
account() { psql_db -U postgres -Atc "select a from qa.ids"; }
snapshot() { psql_db -U postgres -At < qa/pr188/snapshot.sql > "$QA_DIR/raw/snapshot-$1.txt"; [ "$(wc -l < "$QA_DIR/raw/snapshot-$1.txt")" -ge 20 ] || die "snapshot incomplete"; }
unchanged() {
  snapshot "$1"
  diff -u "$QA_DIR/raw/snapshot-seed.txt" "$QA_DIR/raw/snapshot-$1.txt" | tee -a "$QA_DIR/raw/integrity.log" || die "records changed at: $1"
  echo "PASS integrity at $1: every table identical to the seed" | tee -a "$QA_DIR/raw/integrity.log"
}
cutoffs() { psql_db -U postgres -Atc "select coalesce(string_agg(account_id || '=' || confirmed_orders_visible_from, ',' order by account_id), 'none') from public.order_integration_settings where confirmed_orders_visible_from is not null"; }
activate() { psql_db -U postgres -v account_id="$1" -f - < qa/pr188/activate.sql > /dev/null; }
# the rollback exactly as written in the operations document
rollback_doc() { psql_db -U postgres -X "$@" -f - < "$QA_DIR/rollback.sql"; }
must_abort() { # name, expected message, psql args...
  local name="$1" want="$2" before out; shift 2
  before="$(cutoffs)"
  if out="$(rollback_doc "$@" 2>&1)"; then die "rollback did not abort: $name"; fi
  grep -qF -- "$want" <<<"$out" || die "rollback aborted for another reason ($name): $(tail -3 <<<"$out")"
  [ "$(cutoffs)" = "$before" ] || die "an aborted rollback changed the settings: $name"
  echo "PASS rollback aborts: $name ($want)" | tee -a "$QA_DIR/raw/rollback.log"
}

case "$stage" in
  security)
    compose up -d --wait --wait-timeout 180 --pull never db
    compose up -d --pull never runner
    start_listener
    assert db runner
    compose run --rm --no-deps -T --pull never --entrypoint node app /qa/probe.mjs closed
    ;;
  services)
    after security
    for role in authenticator supabase_auth_admin supabase_storage_admin postgres; do
      printf "alter role %s with login password '%s';\n" "$role" "$pw" | psql_db -U supabase_admin
    done
    compose up -d --wait --wait-timeout 240 --pull never auth storage
    wait_for psql_db -U postgres -c "select id, email, raw_user_meta_data from auth.users limit 0"
    wait_for psql_db -U postgres -c "select provider_id from auth.identities limit 0"
    wait_for psql_db -U postgres -c "select id, public, file_size_limit, allowed_mime_types from storage.buckets limit 0"
    wait_for psql_db -U postgres -c "select bucket_id, name, storage.foldername(name) from storage.objects limit 0"
    wait_for psql_db -U postgres -c "select auth.uid()"
    start_listener
    assert auth storage
    ;;
  migrations)
    after services
    [ "$(psql_db -U postgres -Atc "select count(*) from pg_tables where schemaname='public'")" = 0 ] || die "database is not empty"
    [ -f "$NEW_MIGRATION" ] || die "new migration missing"
    n=0
    for file in supabase/migrations/*.sql; do
      [ "$file" = "$NEW_MIGRATION" ] && continue
      psql_db -U postgres < "$file" >> "$QA_DIR/raw/migrations.log" 2>&1 || die "migration failed: $(basename "$file")"
      n=$((n + 1))
    done
    echo "migrations applied before the new one: $n" | tee -a "$QA_DIR/raw/migrations.log"
    ;;
  app)
    after migrations
    compose up -d --pull never rest
    wait_for compose exec -T runner curl -sf --max-time 5 http://rest:3001/ready
    compose up -d --wait --wait-timeout 180 --pull never gw app appbase
    start_listener
    assert db auth rest storage gw app appbase runner
    echo "QA_ISOLATION=PASS"
    ;;
  data)
    after app
    compose exec -T runner node /qa/users.mjs
    psql_db -U postgres < qa/pr188/seed.sql
    psql_db -U postgres -c "notify pgrst, 'reload schema'"
    psql_db -U postgres -Atc "select version()" | tee "$QA_DIR/raw/versions.txt"
    compose exec -T runner curl -sI http://rest:3000/ | grep -i '^server' | tee -a "$QA_DIR/raw/versions.txt" || true
    snapshot seed
    ;;
  scenarios)
    after data
    python3 -I qa/pr188/extract-doc-sql.py '## Rollback del filtro' 0 > "$QA_DIR/rollback.sql"
    A="$(account)"
    B="$(psql_db -U postgres -Atc "select b from qa.ids")"

    spec pre
    unchanged pre-migration

    # the new migration alone, with the production timeouts; NO manual schema reload: the DDL event trigger must do it
    compose exec -T -e PGPASSWORD="$pw" -e PGOPTIONS='-c lock_timeout=2s -c statement_timeout=10s' db \
      psql -h localhost -d postgres -U postgres -X -1 -v ON_ERROR_STOP=1 < "$NEW_MIGRATION" | tee -a "$QA_DIR/raw/migrations.log"
    psql_db -U postgres < supabase/ci/verify-schema.sql >> "$QA_DIR/raw/migrations.log" 2>&1 || die "verify-schema failed"
    [ "$(cutoffs)" = none ] || die "the migration set a cutoff"
    spec null
    unchanged migrated-null

    echo "--- documented read-only queries" >> "$QA_DIR/raw/doc-queries.log"
    python3 -I qa/pr188/extract-doc-sql.py '## GATE 1' 0 | psql_db -U postgres -X -f - >> "$QA_DIR/raw/doc-queries.log"
    python3 -I qa/pr188/extract-doc-sql.py '## GATE 1' 1 | psql_db -U postgres -X -v account_id="$A" -f - >> "$QA_DIR/raw/doc-queries.log"

    activate "$A"
    if activate "$A" 2>/dev/null; then die "a second activation did not abort"; fi
    echo "PASS activation affects exactly one row and refuses to run twice (cutoffs: 1)" | tee -a "$QA_DIR/raw/rollback.log"
    spec on
    unchanged cutoff-active

    must_abort "variable account_id missing" 'syntax error'
    must_abort "account without settings row" 'no tiene fila de configuracion' -v account_id=00000000-0000-4000-8000-000000000000
    must_abort "account without cutoff" 'valor actual inesperado' -v account_id="$B"
    psql_db -U postgres -c "update public.order_integration_settings set confirmed_orders_visible_from = '2026-11-28 05:00:00+00' where account_id = '$A'"
    must_abort "unexpected current value" 'valor actual inesperado' -v account_id="$A"
    psql_db -U postgres -c "update public.order_integration_settings set confirmed_orders_visible_from = '2026-11-29 05:00:00+00' where account_id = '$A'"
    psql_db -U postgres -c "update public.order_integration_settings set confirmed_orders_visible_from = '2026-11-29 05:00:00+00' where account_id = '$B'"
    must_abort "a second account has a cutoff" 'se esperaba 1 cuenta con corte' -v account_id="$A"
    psql_db -U postgres -c "update public.order_integration_settings set confirmed_orders_visible_from = null where account_id = '$B'"
    rollback_doc -v account_id="$A" > /dev/null
    [ "$(cutoffs)" = none ] || die "rollback left a cutoff"
    echo "PASS rollback from the ops document removes the cutoff" | tee -a "$QA_DIR/raw/rollback.log"
    must_abort "second run after success" 'valor actual inesperado' -v account_id="$A"
    spec off
    unchanged after-rollback

    activate "$A"
    spec writes
    rollback_doc -v account_id="$A" > /dev/null
    [ "$(cutoffs)" = none ] || die "rollback left a cutoff"
    spec restored
    ;;
  *) die "unknown stage" ;;
esac
passed
