#!/usr/bin/env bash
# WACRM other-carriers: LOCAL STATIC QA ONLY. Never calls DB, deploys, WhatsApp or production.
set -euo pipefail

fail() { printf 'STOP: %s\n' "$*" >&2; exit 1; }
command -v git >/dev/null || fail 'git not found'
command -v node >/dev/null || fail 'node not found'
command -v npm >/dev/null || fail 'npm not found'
[ -f package.json ] || fail 'Run from WACRM repository root'
[ -d node_modules ] || fail 'Dependencies not installed; do not install here automatically'
BRANCH="$(git branch --show-current)"
[ "$BRANCH" = "feat/other-carriers-manual-foundation-20261202" ] ||
  fail "Wrong branch: ${BRANCH:-detached}"
[ -z "$(git status --porcelain)" ] || fail 'Working tree is not clean'
# No production connection is needed for any of these commands.
# Disable all manual carrier mutations in the child processes.
export WACRM_MANUAL_CARRIER_WRITE_ENABLED=false
export WACRM_MANUAL_CARRIER_PACKAGING_ENABLED=false
export WACRM_MANUAL_CARRIER_SEND_ENABLED=false
export WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED=false
export WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED=false
export WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED=false
export WACRM_MANUAL_CARRIER_STATUS_ENABLED=false
export NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW=false
printf 'STATIC QA: branch=%s, node=%s\n' "$BRANCH" "$(node --version)"
printf '\n[1/3] TypeScript typecheck\n'
npm run typecheck
printf '\n[2/3] ESLint changed manual components only\n'
npm run lint -- \
  src/lib/orders/manual-carrier-ui-gate.ts \
  src/lib/orders/manual-carrier-ui-gate.test.ts \
  src/lib/orders/tracking-mode-validation.ts \
  src/lib/orders/tracking-mode-validation.test.ts \
  src/lib/orders/manual-packaging-template.ts \
  src/lib/orders/manual-carrier-template-safety.ts \
  src/lib/orders/manual-carrier-template-safety.test.ts \
  src/lib/orders/manual-carrier-route-gates.test.ts \
  src/lib/orders/manual-pending-page.ts \
  src/lib/orders/manual-pending-page.test.ts \
  src/lib/orders/manual-packaging-send.ts \
  src/lib/orders/manual-carrier-documents.ts \
  src/lib/orders/manual-carrier-receipt-send.ts \
  src/components/orders/logistics/carrier-order-sections.tsx \
  src/components/orders/logistics/manual-tracking-selector.tsx \
  src/components/orders/logistics/manual-pending-preview.tsx \
  src/components/orders/logistics/manual-carrier-documents-preview.tsx \
  src/components/orders/logistics/logistics-panel.tsx \
  src/components/orders/confirmed-orders-workspace.tsx
printf '\n[3/3] Pure unit tests: no network or database\n'
npx --no-install vitest run \
  src/lib/orders/manual-carrier-ui-gate.test.ts \
  src/lib/orders/manual-tracking-configuration.test.ts \
  src/lib/orders/tracking-mode.test.ts \
  src/lib/orders/tracking-mode-validation.test.ts \
  src/lib/orders/manual-carrier-template-safety.test.ts \
  src/lib/orders/manual-carrier-route-gates.test.ts \
  src/lib/orders/manual-pending-page.test.ts
printf '\nSTATIC_QA_PASS: typecheck, targeted ESLint and pure unit tests passed.\n'
printf 'NOT VERIFIED: SQL migrations, integration, RLS, browser, WhatsApp or Shalom regression.\n'
