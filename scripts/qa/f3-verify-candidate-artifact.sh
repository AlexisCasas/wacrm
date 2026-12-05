#!/usr/bin/env bash
# F3 candidate artifact verification (offline, read-only; never loads an image).
set -euo pipefail
if [[ "$#" -ne 4 ]]; then
  echo "usage: bash scripts/qa/f3-verify-candidate-artifact.sh ARTIFACT_DIR EXPECTED_SOURCE_SHA EXPECTED_TREE_SHA EXPECTED_PUBLIC_BUILD_CONFIG_SHA256" >&2
  exit 2
fi
dir="$1"
expected_sha="$2"
expected_tree="$3"
expected_cfg="$4"
hex40='^[0-9a-f]{40}$'
hex64='^[0-9a-f]{64}$'
[[ "$expected_sha" =~ $hex40 && "$expected_tree" =~ $hex40 && "$expected_cfg" =~ $hex64 ]] || { echo "INVALID_EXPECTATION" >&2; exit 1; }
[[ -d "$dir" && ! -L "$dir" ]] || { echo "BAD_ARTIFACT_DIRECTORY" >&2; exit 1; }
for file in image.tar.gz manifest.txt SHA256SUMS; do
  [[ -f "$dir/$file" && ! -L "$dir/$file" ]] || { echo "MISSING_OR_SYMLINKED_$file" >&2; exit 1; }
done
(
  cd -- "$dir"
  # Prevent checksum file entries from referencing outside files, other files or extra entries.
  [[ "$(wc -l < SHA256SUMS)" -eq 2 ]] || { echo "BAD_CHECKSUM_COUNT" >&2; exit 1; }
  awk '
    { if (length($1) != 64 || $1 ~ /[^0-9a-f]/ || NF != 2) exit 1;
      if ($2 != "image.tar.gz" && $2 != "manifest.txt") exit 1;
      if (seen[$2]++) exit 1;
    }
    END { if (!seen["image.tar.gz"] || !seen["manifest.txt"]) exit 1 }
  ' SHA256SUMS || { echo "BAD_CHECKSUM_MANIFEST" >&2; exit 1; }
  sha256sum -c --status SHA256SUMS || { echo "ARTIFACT_CHECKSUM_MISMATCH" >&2; exit 1; }
  [[ -s image.tar.gz ]] || { echo "EMPTY_IMAGE" >&2; exit 1; }
  # Never source or execute manifest values.
  manifest_value() {
    local key="$1" count
    count="$(grep -c "^$key=" manifest.txt || true)"
    [[ "$count" = "1" ]] || return 1
    sed -n "s/^$key=//p" manifest.txt
  }
  [[ "$(manifest_value SOURCE_SHA)" = "$expected_sha" ]] || { echo "SOURCE_SHA_MISMATCH" >&2; exit 1; }
  [[ "$(manifest_value SOURCE_TREE)" = "$expected_tree" ]] || { echo "SOURCE_TREE_MISMATCH" >&2; exit 1; }
  [[ "$(manifest_value PUBLIC_BUILD_CONFIG_SHA256)" = "$expected_cfg" ]] || { echo "CONFIG_FINGERPRINT_MISMATCH" >&2; exit 1; }
  [[ "$(manifest_value IMAGE_TAG)" = "wacrm-app:f3-candidate-${expected_sha:0:12}" ]] || { echo "IMAGE_TAG_MISMATCH" >&2; exit 1; }
  [[ "$(manifest_value PLATFORM)" = "linux/amd64" ]] || { echo "IMAGE_PLATFORM_MISMATCH" >&2; exit 1; }
  [[ "$(manifest_value REGISTRY_PUSH)" = "false" && "$(manifest_value DEPLOYED)" = "false" ]] || { echo "NOT_ARTIFACT_ONLY" >&2; exit 1; }
  image_id="$(manifest_value IMAGE_ID)" || { echo "IMAGE_ID_MISSING" >&2; exit 1; }
  [[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "BAD_IMAGE_ID" >&2; exit 1; }
  echo "F3_ARTIFACT_INTEGRITY=PASS"
  echo "F3_SOURCE_SHA=$expected_sha"
  echo "F3_IMAGE_NOT_LOADED=true"
  echo "F3_PRODUCTION_NOT_VERIFIED=true"
)
