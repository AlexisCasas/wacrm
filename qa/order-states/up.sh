#!/usr/bin/env bash
# PHASE 2, isolated, one stage per call so that each gate is visible: security -> services -> migrations -> app -> data.
# A stage refuses to run unless the previous one finished. There is no "db reset".
source "$(dirname "$0")/guard.sh"
require_marker
[ -e "$QA_DIR/isolated" ] || die "firewall not installed"
cd "$GITHUB_WORKSPACE"
stage="${1:-}"
case "${QA_SUITE:-}" in functional|perf) bulk=0 ;; volume) bulk=3000 ;; *) die "unknown suite" ;; esac

pw="$(grep ^QA_PG_PASSWORD= "$QA_DIR/qa.env" | cut -d= -f2)"
psql_db() { compose exec -T -e PGPASSWORD="$pw" db psql -h localhost -d postgres -v ON_ERROR_STOP=1 -q "$@"; }
wait_for() { local i; for i in $(seq 1 60); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; die "timeout waiting: $*"; }
after() { [ -e "$QA_DIR/stage.$1" ] || die "stage $1 has not passed"; }
passed() { touch "$QA_DIR/stage.$stage"; echo "QA_STAGE_${stage^^}=PASS"; }

# A real listener on the host while the probes run: reachable from the host at the bridge address, never from a container.
listener=""
start_listener() {
  local d
  d="$(mktemp -d)"
  python3 -I -m http.server 8999 --bind 0.0.0.0 --directory "$d" >/dev/null 2>&1 &
  listener=$!
  trap 'kill "$listener" 2>/dev/null || true' EXIT
  wait_for curl -sf -m 2 http://172.31.250.1:8999/
}
assert() { bash qa/order-states/assert-docker.sh "$@"; }

case "$stage" in
  security)
    compose up -d --wait --wait-timeout 180 --pull never db
    compose up -d --pull never runner
    start_listener
    assert db runner
    compose run --rm --no-deps -T --pull never --entrypoint node app /qa/probe.mjs closed # app image, before the server exists
    ;;
  services)
    after security
    # Passwords of the roles the services log in with (reserved roles need supabase_admin).
    for role in authenticator supabase_auth_admin supabase_storage_admin postgres; do
      printf "alter role %s with login password '%s';\n" "$role" "$pw" | psql_db -U supabase_admin
    done
    compose up -d --wait --wait-timeout 240 --pull never auth storage
    # Objects the application migrations depend on, created by the services themselves.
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
    shopt -s nullglob
    files=(supabase/migrations/*.sql) # bash expands in sorted order
    [ "${#files[@]}" -gt 0 ] || die "no migrations found"
    for file in "${files[@]}"; do
      psql_db -U postgres < "$file" >> "$QA_DIR/raw/migrations.log" 2>&1 || die "migration failed: $(basename "$file")"
    done
    psql_db -U postgres < supabase/ci/verify-schema.sql >> "$QA_DIR/raw/migrations.log" 2>&1 || die "verify-schema failed"
    echo "migrations applied: ${#files[@]}"
    ;;
  app)
    after migrations
    # PostgREST starts after the migrations, so its first schema cache is complete. Readiness = documented admin endpoint.
    compose up -d --pull never rest
    wait_for compose exec -T runner curl -sf --max-time 5 http://rest:3001/ready
    compose up -d --wait --wait-timeout 180 --pull never gw app
    start_listener
    assert db auth rest storage gw app runner
    echo "QA_ISOLATION=PASS"
    ;;
  data)
    after app
    compose exec -T runner node /qa/users.mjs
    psql_db -U postgres -v bulk="$bulk" < qa/order-states/seed.sql
    psql_db -U postgres < qa/order-states/verify.sql
    if [ "$QA_SUITE" = perf ]; then psql_db -U postgres < qa/order-states/perf-seed.sql; fi
    psql_db -U postgres -c "notify pgrst, 'reload schema'"
    ;;
  *) die "unknown stage" ;;
esac
passed
