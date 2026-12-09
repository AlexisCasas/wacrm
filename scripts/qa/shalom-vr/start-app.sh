#!/usr/bin/env bash
# Restart the built app on :3100 inside the locked network group with exactly the VR gates given as arguments (PREVIEW WRITE ACTIVATE DESTINATION).
set -euo pipefail
bash scripts/qa/olva-fix01/stop-server.sh >/dev/null
declare -A name=([PREVIEW]=WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW [WRITE]=WACRM_SHALOM_VOUCHER_REPLACEMENT_WRITE_ENABLED
  [ACTIVATE]=WACRM_SHALOM_VOUCHER_REPLACEMENT_ACTIVATE_ENABLED [DESTINATION]=WACRM_SHALOM_VOUCHER_DESTINATION_CHANGE_ENABLED)
vars=()
for gate in "$@"; do vars+=("${name[$gate]}=true"); done
# VR_OCR=on: the EXISTING Gemini provider is configured against a simulated endpoint (the OCR suggestion for V2/V3 candidates); otherwise it is not configured.
preload="--require $PWD/scripts/qa/olva-fix01/meta-mock.cjs"
if [[ "${VR_OCR:-off}" == on ]]; then
  vars+=(ORDER_OCR_PROVIDER=gemini ORDER_OCR_API_KEY=qa-synthetic-key-not-real ORDER_OCR_MODEL=gemini-qa)
  preload="$preload --require $PWD/scripts/qa/shalom-vr/gemini-mock.cjs"
fi
echo "app gates: ${vars[*]:-none}" | sed -E 's/(ORDER_OCR_API_KEY)=[^ ]*/\1=<synthetic>/' | tee -a app-vr.log
bash scripts/qa/shalom-vr/egress.sh run env "${vars[@]}" "NODE_OPTIONS=--experimental-websocket $preload" \
  nohup npx next start -p 3100 >> app-vr.log 2>&1 &
for _ in $(seq 1 60); do curl -fsS -o /dev/null http://127.0.0.1:3100/login && exit 0; sleep 2; done
echo "app did not start" >&2; tail -50 app-vr.log >&2; exit 1
