#!/usr/bin/env bash
# OFFLINE, READ-ONLY verification of the approved candidate-image artifact BEFORE `docker load`. Touches no container, database, proxy or network.
# Usage: IMAGE_SHA=<40 hex> [EXPECT_PUBLIC_CONFIG_SHA256=<64 hex>] verify-artifact.sh <artifact dir>
# The artifact dir holds SHA256SUMS, manifest.txt and wacrm-candidate-image.tar.gz (output of the workflow `WACRM integration candidate image`).
# Public build config: the fingerprint in manifest.txt must equal the one computed from the LIVE app's NEXT_PUBLIC_* values (computed in memory, never printed),
# or the value given in EXPECT_PUBLIC_CONFIG_SHA256. Without either the control FAILS (never silently skipped).
# Last lines on success: IMAGE_ID=<oci index digest> and CONFIG_DIGEST=<config blob digest> (precheck.sh compares them with the loaded image).
set -uo pipefail
A="${1:?usage: verify-artifact.sh <artifact dir>}"; : "${IMAGE_SHA:?set IMAGE_SHA (40 hex)}"
[[ "$IMAGE_SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "FAIL IMAGE_SHA format"; exit 2; }
BASE_SHA=1719cfd049fd291b811bae5c92944b02276c3c94
fails=0
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
mf() { grep -m1 "^$1=" "$A/manifest.txt" 2>/dev/null | cut -d= -f2-; }

check artifact_files_present "$([ -f "$A/SHA256SUMS" ] && [ -f "$A/manifest.txt" ] && [ -f "$A/wacrm-candidate-image.tar.gz" ] && echo yes || echo no)" yes
[ "$fails" -eq 0 ] || { echo "RESULT=FAIL (artifact incomplete)"; exit 1; }
check sha256sums_valid "$(cd "$A" && sha256sum -c SHA256SUMS >/dev/null 2>&1 && echo yes || echo no)" yes
check sha256sums_covers_tar "$(grep -c ' wacrm-candidate-image.tar.gz$' "$A/SHA256SUMS")" 1
check manifest_source_sha "$(mf SOURCE_SHA)" "$IMAGE_SHA"
check manifest_image_tag "$(mf IMAGE_TAG)" "wacrm-app:vouchers-camera-${IMAGE_SHA:0:8}"
check manifest_platform "$(mf PLATFORM)" linux/amd64
check manifest_base_sha "$(mf BASE_SHA)" "$BASE_SHA"
check manifest_deployed_false "$(mf DEPLOYED)" false
check manifest_registry_push_false "$(mf REGISTRY_PUSH)" false
check manifest_image_id_format "$(mf IMAGE_ID | grep -Ec '^sha256:[0-9a-f]{64}$')" 1

# public build config: manifest fingerprint vs the live app (same algorithm as the workflow: NUL-terminated URL, anon key, site URL, locale)
WANT_CFG="${EXPECT_PUBLIC_CONFIG_SHA256:-}"
if [ -z "$WANT_CFG" ]; then
  WANT_CFG="$(docker exec wacrm-app-1 sh -c 'for v in NEXT_PUBLIC_SUPABASE_URL NEXT_PUBLIC_SUPABASE_ANON_KEY NEXT_PUBLIC_SITE_URL NEXT_PUBLIC_APP_LOCALE; do eval "printf \"%s\\0\" \"\${$v-}\""; done' 2>/dev/null | sha256sum | cut -d' ' -f1)"
  [ "$WANT_CFG" = e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ] && WANT_CFG=""   # empty input = live app unreachable
fi
check public_build_config_matches_live "$(mf PUBLIC_BUILD_CONFIG_SHA256)" "${WANT_CFG:-<live config unavailable: set EXPECT_PUBLIC_CONFIG_SHA256>}"

# inspect the OCI layout inside the tar WITHOUT loading it into Docker
OUT="$(python3 -I - "$A/wacrm-candidate-image.tar.gz" "$IMAGE_SHA" "$(mf IMAGE_ID)" <<'PY' 2>&1
import sys, tarfile, json, re
tar_path, sha, want_id = sys.argv[1:4]
secret = re.compile(r'(SECRET|PASSWORD|TOKEN|SERVICE_ROLE|PRIVATE|DATABASE_URL|ENCRYPTION|API_KEY)', re.I)
res = []
def r(name, ok, extra=''): res.append(('PASS ' if ok else 'FAIL ') + name + ('' if ok else ': ' + extra))
try:
    t = tarfile.open(tar_path, 'r:gz')
    rd = lambda n: t.extractfile(n).read()
    idx = json.loads(rd('index.json')); top = idx['manifests'][0]['digest']
    r('image_id_equals_oci_index_digest', top == want_id, f'index {top} vs manifest {want_id}')
    ind = json.loads(rd('blobs/sha256/' + top.split(':')[1]))
    imgs = [m for m in ind['manifests'] if m.get('platform', {}).get('os') == 'linux' and m.get('platform', {}).get('architecture') == 'amd64']
    r('index_has_linux_amd64_image', len(imgs) == 1, f'{len(imgs)} linux/amd64 manifests')
    am = json.loads(rd('blobs/sha256/' + imgs[0]['digest'].split(':')[1]))
    cd = am['config']['digest']
    cfg = json.loads(rd('blobs/sha256/' + cd.split(':')[1]))
    r('config_os_arch_linux_amd64', (cfg.get('os'), cfg.get('architecture')) == ('linux', 'amd64'), f"{cfg.get('os')}/{cfg.get('architecture')}")
    labels = cfg['config'].get('Labels') or {}
    r('revision_label_equals_image_sha', labels.get('org.opencontainers.image.revision') == sha, str(labels.get('org.opencontainers.image.revision')))
    names = [e.split('=', 1)[0] for e in cfg['config'].get('Env', [])]
    bad = [n for n in names if secret.search(n) and not n.startswith('NEXT_PUBLIC_')]
    r('no_secret_like_env_names', not bad, ','.join(bad))
    hist = ' '.join(h.get('created_by', '') for h in cfg.get('history', []))
    r('no_secret_like_build_history', not re.search(r'(SERVICE_ROLE|SECRET|PASSWORD)\s*=', hist), 'secret-like assignment in build history')
    print('\n'.join(res)); print('IMAGE_ID=' + top); print('CONFIG_DIGEST=' + cd)
except Exception as e:
    print('FAIL tar_inspection: %s' % e)
PY
)"
echo "$OUT" | grep -E '^(PASS|FAIL)'
fails=$((fails + $(echo "$OUT" | grep -c '^FAIL')))
if [ "$fails" -eq 0 ]; then echo "$OUT" | grep -E '^(IMAGE_ID|CONFIG_DIGEST)='; echo "RESULT=PASS (artifact $IMAGE_SHA)"; else echo "RESULT=FAIL: $fails control(s) failed"; exit 1; fi
