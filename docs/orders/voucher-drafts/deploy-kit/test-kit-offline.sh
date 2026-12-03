#!/usr/bin/env bash
# Safe simulation of verify-artifact.sh and verify-kit.sh: positive run plus negative controls on COPIES. No Docker, no database, no production access.
# Usage: IMAGE_SHA=<40 hex> KIT_SHA=<40 hex> PUBLIC_CFG=<64 hex> ARTIFACT_DIR=<artifact> bash test-kit-offline.sh   (run from a checkout of KIT_SHA)
set -uo pipefail
: "${IMAGE_SHA:?}"; : "${KIT_SHA:?}"; : "${PUBLIC_CFG:?}"; : "${ARTIFACT_DIR:?}"
K="$(cd "$(dirname "$0")" && pwd)"; REPO="$(git -C "$K" rev-parse --show-toplevel)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; bad=0
expect() { # name want(0|1) cmd...
  local n=$1 w=$2; shift 2; "$@" >"$T/out" 2>&1; local rc=$?; [ $rc -gt 1 ] && rc=1
  if [ "$rc" = "$w" ]; then echo "PASS sim: $n"; else echo "FAIL sim: $n (exit $rc, wanted $w)"; sed 's/^/    /' "$T/out" | tail -5; bad=$((bad + 1)); fi; }
art() { IMAGE_SHA=${ISHA:-$IMAGE_SHA} EXPECT_PUBLIC_CONFIG_SHA256=$PUBLIC_CFG bash "$K/verify-artifact.sh" "$1"; }
mut() { rm -rf "$T/a"; cp -r "$ARTIFACT_DIR" "$T/a"; "$@"; }
expect artifact_genuine 0 art "$ARTIFACT_DIR"
mut bash -c "printf x >> $T/a/wacrm-candidate-image.tar.gz";                         expect artifact_tampered_tar 1 art "$T/a"
mut sed -i 's/^DEPLOYED=false/DEPLOYED=true/' "$T/a/manifest.txt";                    expect artifact_deployed_true 1 art "$T/a"
mut sed -i 's/^REGISTRY_PUSH=false/REGISTRY_PUSH=true/' "$T/a/manifest.txt";          expect artifact_registry_push 1 art "$T/a"
mut sed -i 's#^PLATFORM=.*#PLATFORM=linux/arm64#' "$T/a/manifest.txt";                expect artifact_wrong_arch 1 art "$T/a"
mut sed -i 's/^BASE_SHA=1719/BASE_SHA=1718/' "$T/a/manifest.txt";                     expect artifact_wrong_base 1 art "$T/a"
mut sed -i 's/^IMAGE_ID=sha256:./IMAGE_ID=sha256:0/' "$T/a/manifest.txt";             expect artifact_wrong_image_id 1 art "$T/a"
mut sed -i 's/^PUBLIC_BUILD_CONFIG_SHA256=./PUBLIC_BUILD_CONFIG_SHA256=0/' "$T/a/manifest.txt"; expect artifact_wrong_public_config 1 art "$T/a"
ISHA=${IMAGE_SHA%?}0 expect artifact_other_image_sha 1 art "$ARTIFACT_DIR"
git clone -q --shared "$REPO" "$T/kit" && git -C "$T/kit" checkout -q "$KIT_SHA" || { echo "FAIL sim: cannot checkout KIT_SHA"; exit 1; }
kit() { IMAGE_SHA=${ISHA:-$IMAGE_SHA} KIT_SHA=${KSHA:-$KIT_SHA} R=$T/kit bash "$K/verify-kit.sh"; }
expect kit_genuine 0 kit
ISHA=1719cfd049fd291b811bae5c92944b02276c3c94 expect kit_vs_production_base_has_app_changes 1 kit      # app code differs from the base: must be refused
ISHA=$KIT_SHA KSHA=$KIT_SHA expect kit_same_sha 0 kit
KSHA=$IMAGE_SHA expect kit_checkout_is_not_kit_sha 1 kit
echo x >> "$T/kit/README.md"; expect kit_dirty_checkout 1 kit
# postcheck.sh log filter: only RECOVERED gateway retries are ignored; everything else is still counted
. "$K/log-filter.sh"
H='[gateway-retry] 503 retried'
counted() { printf '%b\n' "$1" | drop_recovered_gateway_retries | grep -cE ' 5[0-9][0-9] |Unhandled|TypeError'; }
lines() { [ "$(counted "$2")" = "$1" ]; }
ok1="$H { operation: 'inbound_dispatch_begin', retries: 1, recovered: true }"
ok5="$H {\n  operation: 'inbound_dispatch_skip_legacy',\n  retries: 2,\n  recovered: true\n}"
expect log_recovered_one_line 0 lines 0 "$ok1"
expect log_recovered_five_lines 0 lines 0 "$ok5"
expect log_unrecovered_one_line 0 lines 1 "${ok1/recovered: true/recovered: false}"
expect log_unrecovered_five_lines 0 lines 1 "${ok5/recovered: true/recovered: false}"
expect log_extra_field 0 lines 1 "$H { operation: 'x', retries: 1, recovered: true, status: 500 }"
expect log_trailing_text 0 lines 1 "$ok1 TypeError"
expect log_truncated_block_keeps_next_error 0 lines 2 "$H {\n  operation: 'x',\nTypeError: boom"
expect log_truncated_at_end 0 lines 1 "$H {"
expect log_real_error_next_to_recovered 0 lines 2 "$ok1\nGET /api/x 500 in 5ms\n$ok5\nUnhandled rejection"
[ $bad -eq 0 ] && echo "SIMULATIONS=PASS" || { echo "SIMULATIONS=FAIL ($bad)"; exit 1; }
