#!/usr/bin/env bash
# B0, the only stage with network: preflight, image pulls and builds. NO credential exists yet: the application is built
# with a public placeholder and the one-run keys are created afterwards (seal.sh). No database, no application is started.
source "$(dirname "$0")/guard.sh"
require_pristine
cd "$GITHUB_WORKSPACE"

# No .env file other than the examples, and no credential inherited from the runner.
found="$(find . -name '.env*' ! -name '*.example' -not -path './node_modules/*' -not -path './.git/*')"
[ -z "$found" ] || die "unexpected env files: $found"
bad="$(compgen -e | grep -E '^(SUPABASE_|NEXT_PUBLIC_|META_|SHALOM_|INKACLICK_|MANYCHAT_|WHATSAPP_|GOOGLE_SHEETS_|OPENAI_|GEMINI_)|^(DATABASE_URL|POSTGRES_PASSWORD|PGHOST|PGPASSWORD|ENCRYPTION_KEY)$' || true)"
[ -z "$bad" ] || die "unexpected variables present: $(echo "$bad" | tr '\n' ' ')"

umask 077
mkdir -p "$QA_DIR/raw" "$QA_DIR/evidence"
echo "$QA_PROJECT" > "$QA_DIR/marker"

# Same tags as compose.yml (compose cannot be used yet: it requires the keys). A missing one fails later with --pull never.
for image in supabase/postgres:17.6.1.136 supabase/gotrue:v2.189.0 postgrest/postgrest:v14.12 supabase/storage-api:v1.60.4 caddy:2-alpine; do
  docker pull --quiet "$image"
done
docker build --quiet -t qa-orders-app:build \
  --build-arg NEXT_PUBLIC_SUPABASE_URL=http://gw:8000 \
  --build-arg NEXT_PUBLIC_SUPABASE_ANON_KEY=qa-anon-placeholder-not-a-key-7f3a91 \
  --build-arg NEXT_PUBLIC_SITE_URL=http://app:3000 \
  --build-arg NEXT_PUBLIC_APP_LOCALE=es .
docker build --quiet -t qa-orders-runner:run -f qa/order-states/runner.Dockerfile qa/order-states

# What was actually used, so the tags can be pinned by digest after a first approved run.
docker image ls --digests --format '{{.Repository}}:{{.Tag}} {{.Digest}} {{.ID}}' > "$QA_DIR/raw/images.txt"

# Positive control: on an OPEN network the probes must reach the internet, otherwise their later failures would prove nothing.
docker run --rm --label "com.docker.compose.project=$QA_PROJECT" \
  -v "$PWD/qa/order-states/probe.mjs:/qa/probe.mjs:ro" qa-orders-runner:run node /qa/probe.mjs open
echo "QA_PREPARE=PASS"
