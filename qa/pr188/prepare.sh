#!/usr/bin/env bash
# B0, the only stage with network: image pulls and builds, no credential yet. BOTH applications are built from `git archive` of their exact commit.
source "$(dirname "$0")/guard.sh"
require_pristine
cd "$GITHUB_WORKSPACE"
bad="$(compgen -e | grep -E '^(SUPABASE_|NEXT_PUBLIC_|META_|SHALOM_|INKACLICK_|MANYCHAT_|WHATSAPP_|GOOGLE_SHEETS_|OPENAI_|GEMINI_)|^(DATABASE_URL|POSTGRES_PASSWORD|PGHOST|PGPASSWORD|ENCRYPTION_KEY)$' || true)"
[ -z "$bad" ] || die "unexpected variables present: $(echo "$bad" | tr '\n' ' ')"
umask 077
mkdir -p "$QA_DIR/raw" "$QA_DIR/evidence"
echo "$QA_PROJECT" > "$QA_DIR/marker"
for image in supabase/postgres:17.6.1.136 supabase/gotrue:v2.189.0 postgrest/postgrest:v14.12 supabase/storage-api:v1.60.4 caddy:2-alpine; do
  docker pull --quiet "$image"
done
for pair in "base:$BASE_SHA:appbase" "cand:$CANDIDATE_SHA:app"; do
  IFS=: read -r tag sha host <<<"$pair"
  src="$(mktemp -d)"
  git archive "$sha" | tar -x -C "$src"
  docker build --quiet -t "qa-pr188-app:$tag-build" \
    --build-arg NEXT_PUBLIC_SUPABASE_URL=http://gw:8000 \
    --build-arg NEXT_PUBLIC_SUPABASE_ANON_KEY=qa-anon-placeholder-not-a-key-7f3a91 \
    --build-arg NEXT_PUBLIC_SITE_URL="http://$host:3000" \
    --build-arg NEXT_PUBLIC_APP_LOCALE=es "$src"
  echo "built $tag from $sha (tree $(git rev-parse "$sha^{tree}"))" | tee -a "$QA_DIR/raw/images.txt"
done
docker build --quiet -t qa-orders-runner:run -f qa/pr188/runner.Dockerfile qa/pr188
docker image ls --digests --format '{{.Repository}}:{{.Tag}} {{.Digest}} {{.ID}}' >> "$QA_DIR/raw/images.txt"
docker run --rm --label "com.docker.compose.project=$QA_PROJECT" \
  -v "$PWD/qa/pr188/probe.mjs:/qa/probe.mjs:ro" qa-orders-runner:run node /qa/probe.mjs open
echo "QA_PREPARE=PASS"
