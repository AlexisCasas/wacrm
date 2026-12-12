#!/usr/bin/env bash
# CI-ONLY. Runs the built twin image (same source/Dockerfile/public flags; loopback Supabase) as a container and drives one Playwright phase (A,B,C,F,G,INT04,AC).
# drives one Playwright phase against it. Usage: image-run.sh <image> <phase> <server-flags: base|bc|off|on>
# The container is the image exactly as built; only runtime env (never baked) and the QA mock are added.
set -euo pipefail
image="$1"; phase="$2"; flags="$3"
name=rf4-img
docker rm -f "$name" >/dev/null 2>&1 || true
if curl -s -o /dev/null --max-time 1 http://127.0.0.1:3100/login; then echo 'port 3100 still in use' >&2; exit 1; fi
log="${RUNNER_TEMP}/meta-img-${phase}.jsonl"; ctrl="${RUNNER_TEMP}/ctrl-img-${phase}.json"
: > "$log"; echo '{"mode":"ok"}' > "$ctrl"; chmod 666 "$log" "$ctrl"
env_args=(-e PORT=3100 -e HOSTNAME=127.0.0.1 -e SUPABASE_SERVICE_ROLE_KEY -e ENCRYPTION_KEY -e META_APP_SECRET
  -e "META_MOCK_LOG=$log" -e "META_MOCK_CONTROL=$ctrl"
  -e "NODE_OPTIONS=--experimental-websocket --require /qa/meta-mock.cjs"
  -e WACRM_MANUAL_CARRIER_WRITE_ENABLED=true -e WACRM_MANUAL_CARRIER_STATUS_ENABLED=true
  -e WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED=true)
case "$flags" in
  base) ;;
  bc) env_args+=(-e WACRM_MANUAL_CARRIER_PACKAGING_ENABLED=true -e WACRM_MANUAL_CARRIER_SEND_ENABLED=true -e WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED=false) ;;
  off) env_args+=(-e WACRM_MANUAL_CARRIER_PACKAGING_ENABLED=true -e WACRM_MANUAL_CARRIER_SEND_ENABLED=false -e WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED=false) ;;
  on) env_args+=(-e WACRM_MANUAL_CARRIER_PACKAGING_ENABLED=true -e WACRM_MANUAL_CARRIER_SEND_ENABLED=true
       -e WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED=true -e WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED=true
       -e WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED=true -e WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED=true) ;;
  *) echo "bad flags mode $flags" >&2; exit 1 ;;
esac
docker run -d --name "$name" --network host --user "$(id -u):$(id -g)" \
  -v "$PWD/scripts/qa/olva-fix01/meta-mock.cjs:/qa/meta-mock.cjs:ro" -v "${RUNNER_TEMP}:${RUNNER_TEMP}" \
  "${env_args[@]}" "$image" >/dev/null
trap 'docker logs "$name" > "app-img-${phase}.log" 2>&1 || true; docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
for i in $(seq 1 60); do curl -fsS -o /dev/null http://127.0.0.1:3100/login && break; sleep 2; done
curl -fsS -o /dev/null http://127.0.0.1:3100/login
export META_MOCK_LOG="$log" META_MOCK_CONTROL="$ctrl" FIX01_PHASE="$phase"
if [ "$phase" = AC ]; then
  npx playwright test -c scripts/qa/admin-close/playwright.config.mjs
elif [ "$phase" = INT04 ]; then
  node scripts/qa/olva-int04/e2e/seed.mjs
  npx playwright test -c scripts/qa/olva-int04/e2e/playwright.config.mjs
else
  if [ "$phase" = C ]; then node scripts/qa/olva-fix01/seed-pp.mjs; fi
  npx playwright test -c scripts/qa/olva-fix01/playwright.config.mjs
fi
