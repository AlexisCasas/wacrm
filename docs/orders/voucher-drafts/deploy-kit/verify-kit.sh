#!/usr/bin/env bash
# OFFLINE, READ-ONLY (git only): proves the kit checkout (KIT_SHA) carries exactly the approved image code (IMAGE_SHA).
# Usage: IMAGE_SHA=<40 hex> KIT_SHA=<40 hex> R=<checkout of KIT_SHA> verify-kit.sh
# KIT_SHA may differ from IMAGE_SHA only by QA scripts, the two workflow files and kit/docs files: no app code, migration, dependency or ops/deploy change.
set -uo pipefail
: "${IMAGE_SHA:?set IMAGE_SHA}"; : "${KIT_SHA:?set KIT_SHA}"; : "${R:?set R}"
for v in "$IMAGE_SHA" "$KIT_SHA"; do [[ "$v" =~ ^[0-9a-f]{40}$ ]] || { echo "FAIL sha format"; exit 2; }; done
BASE_SHA=1719cfd049fd291b811bae5c92944b02276c3c94
ALLOWED='^(\.github/workflows/wacrm-integ-candidate-image\.yml|\.github/workflows/migrations\.yml|scripts/qa/voucher-drafts/verify-owner-procedure\.sh|docs/orders/voucher-drafts/.+\.(md|sh))$'
fails=0
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
g() { git -C "$R" "$@" 2>/dev/null; }
check kit_checkout_is_kit_sha "$(g rev-parse HEAD)" "$KIT_SHA"
check kit_checkout_clean "$(g status --porcelain | wc -l)" 0
check image_sha_exists "$(g cat-file -t "$IMAGE_SHA")" commit
check production_base_is_ancestor_of_image "$(g merge-base --is-ancestor "$BASE_SHA" "$IMAGE_SHA" && echo yes || echo no)" yes
check image_sha_is_ancestor_of_kit "$(g merge-base --is-ancestor "$IMAGE_SHA" "$KIT_SHA" && echo yes || echo no)" yes
EXTRA="$(g diff --name-only "$IMAGE_SHA" "$KIT_SHA" | grep -Evc "$ALLOWED")"
check kit_differs_from_image_only_in_qa_and_docs "$EXTRA" 0
[ "$EXTRA" = 0 ] || g diff --name-only "$IMAGE_SHA" "$KIT_SHA" | grep -Ev "$ALLOWED" | sed 's/^/  unexpected change: /'
check no_app_migration_dependency_ops_change "$(g diff --name-only "$IMAGE_SHA" "$KIT_SHA" -- src supabase ops package.json package-lock.json Dockerfile next.config.ts next.config.mjs messages | wc -l)" 0
if [ "$fails" -eq 0 ]; then echo "RESULT=PASS (kit $KIT_SHA == image $IMAGE_SHA + QA/docs only)"; else echo "RESULT=FAIL: $fails control(s) failed"; exit 1; fi
