#!/usr/bin/env bash
# Browser and HTTP tests, inside the runner container (no route outside the QA network).
# QA_PHASE=bootstrap runs only the browser isolation test; QA_PHASE=functional adds the suite.
source "$(dirname "$0")/guard.sh"
require_marker
[ -e "$QA_DIR/stage.data" ] || die "stage data has not passed"
cd "$GITHUB_WORKSPACE"
case "${QA_SUITE:-}" in functional|volume|perf) ;; *) die "unknown suite" ;; esac
case "${QA_PHASE:-}" in
  bootstrap) specs=(isolation.spec) ;;
  functional) specs=(isolation.spec "$QA_SUITE.spec") ;;
  *) die "unknown phase" ;;
esac
compose exec -T -w /qa -e QA_SUITE="$QA_SUITE" runner \
  npx --no-install playwright test -c e2e/playwright.config.mjs "${specs[@]}" 2>&1 | tee "$QA_DIR/raw/tests.log" \
  | node -e 'require("readline").createInterface({input:process.stdin}).on("line",(l)=>console.log(l.replace(/eyJ[\w-]+\.[\w-]+\.[\w-]+|base64-[\w+\/=-]{16,}|postgres(ql)?:\/\/\S+/g,"[redacted]")))'
echo "QA_TESTS_${QA_PHASE^^}=PASS"
