#!/usr/bin/env bash
# Offline tests with synthetic bytes: NEVER contacts production or Docker.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
verify="$repo/scripts/qa/f3-verify-candidate-artifact.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
release="$tmp/release"
mkdir -p "$release"
source_sha="$(printf 'a%.0s' {1..40})"
tree_sha="$(printf 'b%.0s' {1..40})"
cfg_sha="$(printf 'c%.0s' {1..64})"
image_id="$(printf 'd%.0s' {1..64})"
printf 'synthetic-not-a-docker-image' | gzip -1 > "$release/image.tar.gz"
write_manifest() {
  cat > "$release/manifest.txt" <<EOF
SOURCE_SHA=$source_sha
SOURCE_TREE=$tree_sha
IMAGE_ID=sha256:$image_id
IMAGE_TAG=wacrm-app:f3-candidate-${source_sha:0:12}
PLATFORM=linux/amd64
PUBLIC_BUILD_CONFIG_SHA256=$cfg_sha
REGISTRY_PUSH=false
DEPLOYED=false
EOF
}
checksums() {
  (cd "$release" && sha256sum image.tar.gz manifest.txt > SHA256SUMS)
}
fail_if_passes() {
  if bash "$verify" "$release" "$source_sha" "$tree_sha" "$cfg_sha" > "$tmp/out" 2>&1; then
    echo "Expected rejection, got PASS" >&2
    exit 1
  fi
}
write_manifest
checksums
bash "$verify" "$release" "$source_sha" "$tree_sha" "$cfg_sha" | grep -Fx 'F3_ARTIFACT_INTEGRITY=PASS'
# Altered image content must fail.
printf 'corrupt' >> "$release/image.tar.gz"
fail_if_passes
printf 'synthetic-not-a-docker-image' | gzip -1 > "$release/image.tar.gz"
checksums
# Wrong release SHA, even with valid checksums, must fail.
sed -i "s/^SOURCE_SHA=.*/SOURCE_SHA=$(printf 'e%.0s' {1..40})/" "$release/manifest.txt"
checksums
fail_if_passes
write_manifest
checksums
# Incorrect public build configuration must fail.
sed -i "s/^PUBLIC_BUILD_CONFIG_SHA256=.*/PUBLIC_BUILD_CONFIG_SHA256=$(printf 'f%.0s' {1..64})/" "$release/manifest.txt"
checksums
fail_if_passes
write_manifest
checksums
# Duplicate SHA or additional checksum entry must fail.
printf '0000000000000000000000000000000000000000000000000000000000000000  unknown.txt\n' >> "$release/SHA256SUMS"
fail_if_passes
checksums
# Refuse symlink payload.
mv "$release/image.tar.gz" "$tmp/image.tar.gz"
ln -s "$tmp/image.tar.gz" "$release/image.tar.gz"
fail_if_passes
rm "$release/image.tar.gz"
mv "$tmp/image.tar.gz" "$release/image.tar.gz"
checksums
bash "$verify" "$release" "$source_sha" "$tree_sha" "$cfg_sha" > "$tmp/out"
grep -Fx 'F3_ARTIFACT_INTEGRITY=PASS' "$tmp/out"
echo 'F3_ARTIFACT_VERIFIER_TESTS=PASS'
