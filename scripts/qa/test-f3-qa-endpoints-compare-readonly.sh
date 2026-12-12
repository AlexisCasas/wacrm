#!/usr/bin/env bash
# Only a fake Docker. Proves: the gate fails closed, no value is ever printed, a shared database/key is BLOCKED, and nothing but `docker inspect` is called.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export F3_FAKE_DOCKER_CALLS="$tmp/calls"
cat >"$tmp/bin/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$F3_FAKE_DOCKER_CALLS"
[[ "$1" == inspect && "$2" == --format && "$#" == 4 ]] || exit 8
name="$4"
case "$name" in qa-app|qa-auth|prod-app|prod-auth) : ;; *) exit 9 ;; esac
case "$3" in
  '{{.Id}}') echo "fake-id-$name" ;;
  *'.Config.Env'*)
    echo "NODE_ENV=production"
    echo "PORT=3000"
    if [[ "$name" == qa-* ]]; then side=qa; else side=prod; fi
    db="postgresql://postgres:pw-$side@db-$side:5432/postgres"
    jwt="jwt-secret-$side"
    [[ "${F3_MOCK_SHARED_DB:-0}" == 1 ]] && db="postgresql://postgres:pw-qa@db.shared.example.invalid:5432/postgres?sslmode=require"
    [[ "${F3_MOCK_SHARED_DB:-0}" == 1 && "$side" == prod ]] && db="postgresql://other:different-pw@db.shared.example.invalid:5432/postgres"
    [[ "${F3_MOCK_SHARED_JWT:-0}" == 1 ]] && jwt="jwt-secret-shared-TOPSECRET"
    echo "DATABASE_URL=$db"
    echo "SUPABASE_JWT_SECRET=$jwt"
    echo "NEXT_PUBLIC_SUPABASE_URL=https://$side.example.invalid"
    echo "SUPABASE_INTERNAL_URL=http://kong:8000"
    echo "POSTGRES_DB=postgres"
    echo "UNRELATED_FLAG=same"
    ;;
  *) exit 10 ;;
esac
MOCK
chmod 700 "$tmp/bin/docker"
run() { PATH="$tmp/bin:$PATH" bash "$root/scripts/qa/f3-qa-endpoints-compare-readonly.sh" "qa-app,qa-auth" "prod-app,prod-auth"; }

# 1. without the explicit flag it reads nothing
: >"$F3_FAKE_DOCKER_CALLS"
if run >"$tmp/noflag"; then echo 'Expected the missing flag to block' >&2; exit 1; fi
grep -Fq 'RESULT=BLOCKED: reading container environments needs F3_AUDIT_ALLOW_ENV_FINGERPRINT=1' "$tmp/noflag"
[[ ! -s "$F3_FAKE_DOCKER_CALLS" ]] || { echo 'Docker was called without the flag' >&2; exit 1; }

# 2. distinct stacks: review required, never a PASS, and no value in the output
F3_AUDIT_ALLOW_ENV_FINGERPRINT=1 run >"$tmp/safe"
grep -Fxq 'RESULT=REVIEW_REQUIRED: no common secret or public endpoint among the compared variables' "$tmp/safe"
grep -Fxq 'CONCLUSION=NO-GO' "$tmp/safe"
grep -Fxq 'SHARED_SECRET_OR_PUBLIC_ENDPOINT=0' "$tmp/safe"
# internal names and low-entropy settings equal in both stacks are listed for review, never blocked, and never printed
grep -Fxq 'SHARED_INTERNAL_OR_PLAIN_SETTINGS_FOR_REVIEW=2' "$tmp/safe"
grep -Fxq '  SUPABASE_INTERNAL_URL' "$tmp/safe"
grep -Fxq '  POSTGRES_DB' "$tmp/safe"
# 3. a shared database (same host/port/path, different credentials and query) and a shared secret are BLOCKED, naming the variable only
for v in DB JWT; do
  if env F3_AUDIT_ALLOW_ENV_FINGERPRINT=1 "F3_MOCK_SHARED_$v=1" PATH="$tmp/bin:$PATH" bash "$root/scripts/qa/f3-qa-endpoints-compare-readonly.sh" "qa-app,qa-auth" "prod-app,prod-auth" >"$tmp/shared-$v"; then
    echo "Shared $v incorrectly accepted" >&2; exit 1
  fi
  grep -Fxq 'CONCLUSION=NO-GO' "$tmp/shared-$v"
  grep -Fq 'RESULT=BLOCKED: QA and production share a secret or a public endpoint' "$tmp/shared-$v"
done
grep -Fxq '  DATABASE_URL' "$tmp/shared-DB"
grep -Fxq '  SUPABASE_JWT_SECRET' "$tmp/shared-JWT"
# 4. no value, no credential and no host ever reaches the output
cat "$tmp"/safe "$tmp"/shared-* "$tmp"/noflag >"$tmp/all"
for secret in 'pw-qa' 'pw-prod' 'different-pw' 'jwt-secret' 'TOPSECRET' 'db.shared' 'kong:8000' 'db-qa' 'db-prod' 'example.invalid'; do
  if grep -Fq "$secret" "$tmp/all"; then echo "A value leaked into the output: $secret" >&2; exit 1; fi
done
# 5. only `docker inspect --format ... name` was called, never exec, run, start, logs, cp or a shell
if grep -v -E '^inspect --format ' "$F3_FAKE_DOCKER_CALLS" | grep -q .; then echo 'Docker was used for something other than inspect' >&2; exit 1; fi
# 6. blocked inputs
if F3_AUDIT_ALLOW_ENV_FINGERPRINT=1 PATH="$tmp/bin:$PATH" bash "$root/scripts/qa/f3-qa-endpoints-compare-readonly.sh" "qa-app,prod-app" "prod-app,prod-auth" >"$tmp/dup"; then echo 'Expected cross-listed block' >&2; exit 1; fi
grep -Fq 'RESULT=BLOCKED: duplicate/cross-listed container name' "$tmp/dup"
if F3_AUDIT_ALLOW_ENV_FINGERPRINT=1 PATH="$tmp/bin:$PATH" bash "$root/scripts/qa/f3-qa-endpoints-compare-readonly.sh" "qa-app" "" >"$tmp/empty"; then echo 'Expected empty-list block' >&2; exit 1; fi
grep -Fq 'RESULT=BLOCKED: both QA and production container lists are required' "$tmp/empty"
echo 'F3_QA_ENDPOINTS_COMPARE_TEST=PASS'
