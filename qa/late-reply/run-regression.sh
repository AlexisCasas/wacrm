#!/usr/bin/env bash
# FLOW-01 regression: the existing engine integration suites, unchanged, against the production commit and against this branch.
# One disposable PostgreSQL 17 + PostgREST per suite on an --internal Docker network (no ports, no internet, no Meta, simulated sends).
# Usage: qa/late-reply/run-regression.sh <checkout-dir> <out-dir>
set -euo pipefail
TREE="$(cd "$1" && pwd)"; OUT="$2"; mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
IMAGE="${QA_PG_IMAGE:-supabase/postgres:17.6.1.136}"; REST_IMAGE="${QA_POSTGREST_IMAGE:-postgrest/postgrest:v14.17}"
cd "$TREE"
for SUITE in customer-reply durable-wait replace-waiting-run subflow-exec; do
  ID="$$-$SUITE"; NET="f01-net-$ID"; DB="f01-db-$ID"; REST="f01-rest-$ID"
  SECRET="qa-only-$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 40)"
  docker network create --internal "$NET" >/dev/null
  docker run -d --name "$DB" --network "$NET" -e POSTGRES_PASSWORD=qa "$IMAGE" >/dev/null
  psql_() { docker exec -i -e PGOPTIONS="-c client_min_messages=warning" "$DB" psql -U supabase_admin -h /var/run/postgresql -d postgres -v ON_ERROR_STOP=1 -q "$@"; }
  for _ in $(seq 1 120); do sleep 1; log="$(docker logs "$DB" 2>&1 || true)"
    if grep -q 'PostgreSQL init process complete' <<<"$log" && [ "$(grep -c 'ready to accept connections' <<<"$log")" -ge 2 ] && psql_ -Atc 'select 1' >/dev/null 2>&1; then break; fi; done
  psql_ < qa/flows-safe-save/bootstrap.sql >/dev/null
  for f in supabase/migrations/*.sql; do psql_ < "$f" >/dev/null 2>"$OUT/migration.err" || { echo "migration failed: $f" >&2; tail -5 "$OUT/migration.err" >&2; exit 1; }; done
  psql_ -c "ALTER ROLE authenticator WITH LOGIN PASSWORD 'qa'" >/dev/null
  psql_ -c "CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS \$\$ select coalesce(nullif(current_setting('request.jwt.claim.sub', true), ''), (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'))::uuid \$\$" >/dev/null
  psql_ < qa/flows-safe-save/fixtures.sql >/dev/null
  docker run -d --name "$REST" --network "$NET" -e PGRST_DB_URI="postgres://authenticator:qa@$DB:5432/postgres" -e PGRST_DB_SCHEMAS=public -e PGRST_DB_ANON_ROLE=anon -e PGRST_JWT_SECRET="$SECRET" -e PGRST_ADMIN_SERVER_PORT=3001 "$REST_IMAGE" >/dev/null
  IP=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" "$REST")
  for _ in $(seq 1 60); do [ "$(curl -s -o /dev/null -w '%{http_code}' "http://$IP:3001/ready" 2>/dev/null)" = 200 ] && break; sleep 1; done
  # A failing test is data here (the comparison decides), not a reason to stop.
  QA_REST_URL="http://$IP:3000" QA_JWT_SECRET="$SECRET" QA_PG_CONTAINER="$DB" QA_ENGINE_ADMIN_NOW=1 \
    npx vitest run "src/lib/flows/$SUITE.engine.http.test.ts" --no-file-parallelism --reporter=default --reporter=json --outputFile.json="$OUT/$SUITE.json" || true
  docker rm -f "$REST" "$DB" >/dev/null; docker network rm "$NET" >/dev/null
done
