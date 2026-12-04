#!/usr/bin/env bash
# F3 QA certification: do the QA and the production containers point at the SAME database, Auth, Storage, buckets, keys or external services?
# It closes the gap that f3-qa-isolation-compare-readonly.sh declares (it only compares Docker networks, mounts and ports).
#
# READ-ONLY and NO VALUE EVER PRINTED. It runs `docker inspect` (no exec, no start, no logs, no database or HTTP connection). It has to read the
# container environment to compare it, so it refuses to run unless the operator sets F3_AUDIT_ALLOW_ENV_FINGERPRINT=1 on purpose, with separate
# authorization. Values are reduced to a salted SHA-256 fingerprint inside the process (random salt per run, never printed or stored); URLs lose their
# credentials, query and fragment first. Only variable NAMES and the counts of equal/different pairs reach the output.
#
# Usage: F3_AUDIT_ALLOW_ENV_FINGERPRINT=1 bash scripts/qa/f3-qa-endpoints-compare-readonly.sh 'qa-app,qa-auth' 'prod-app,prod-auth'
# Exit 0 = REVIEW_REQUIRED (nothing shared among the compared variables; NOT proof of isolation), 2 = blocked input, 3 = shared value found.
set -euo pipefail

echo 'F3_QA_ENDPOINTS_COMPARE=NO-GO (read-only environment fingerprint; no QA authorization implied)'
if [[ "${F3_AUDIT_ALLOW_ENV_FINGERPRINT:-}" != "1" ]]; then
  echo 'RESULT=BLOCKED: reading container environments needs F3_AUDIT_ALLOW_ENV_FINGERPRINT=1 and a separate authorization'
  exit 2
fi
qa_csv="${1:-}"
prod_csv="${2:-}"
if [[ -z "$qa_csv" || -z "$prod_csv" ]]; then echo 'RESULT=BLOCKED: both QA and production container lists are required'; exit 2; fi
command -v docker >/dev/null 2>&1 || { echo 'RESULT=BLOCKED: Docker unavailable'; exit 2; }
command -v sha256sum >/dev/null 2>&1 || { echo 'RESULT=BLOCKED: sha256sum unavailable'; exit 2; }
IFS=',' read -r -a qa <<< "$qa_csv"
IFS=',' read -r -a prod <<< "$prod_csv"
declare -A seen=()
for name in "${qa[@]}" "${prod[@]}"; do
  [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || { echo 'RESULT=BLOCKED: invalid container identifier'; exit 2; }
  [[ -z "${seen[$name]:-}" ]] || { echo 'RESULT=BLOCKED: duplicate/cross-listed container name'; exit 2; }
  seen["$name"]=1
  docker inspect --format '{{.Id}}' "$name" >/dev/null 2>&1 || { echo "RESULT=BLOCKED: unknown container $name"; exit 2; }
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"
salt="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"

# Variables that identify or open a shared resource.
interesting='(SUPABASE|DATABASE|POSTGRES|PG(HOST|PORT|DATABASE|USER|PASSWORD)|DB_|JWT|ANON_KEY|SERVICE_ROLE|STORAGE|BUCKET|S3_|SITE_URL|APP_URL|AUTH|WEBHOOK|META_|WHATSAPP|SHEETS|GOOGLE|REDIS|SMTP|SECRET|TOKEN|API_KEY|ENCRYPTION|CRON)'
# Expected to be equal and harmless.
expected_equal='^(NODE_ENV|PORT|HOSTNAME|TZ|NEXT_TELEMETRY_DISABLED|[A-Z_]*API_VERSION)$'
# Class of a value. A shared SECRET or a shared PUBLIC ENDPOINT blocks (same key, same service). A shared internal name (http://kong:8000, localhost) or a
# low-entropy setting (POSTGRES_DB=postgres, PGPORT=5432) is normal between two separate stacks: it is listed for review, never a block.
secret_key='(JWT|SECRET|PASSWORD|PASSWD|TOKEN|API_KEY|ANON_KEY|SERVICE_ROLE|ENCRYPTION|PRIVATE)'
endpoint_key='(URL|URI|HOST|ENDPOINT|DSN|WEBHOOK)'

classify() { # key value -> prints class on stdout and the (credential-free) value to compare on the second line
  local key="$1" val="$2" host=""
  if [[ "$key" =~ $secret_key ]]; then printf 'secret\n%s\n' "$val"; return; fi
  if [[ "$val" =~ ^[a-zA-Z][a-zA-Z0-9+.-]*:// ]]; then
    # keep scheme, host, port and path only: no user, no password, no query
    val="$(printf '%s' "$val" | sed -E 's#^([a-zA-Z][a-zA-Z0-9+.-]*://)([^/@]*@)?([^/?\#]*)(/[^?\#]*)?.*#\1\3\4#')"
    host="$(printf '%s' "$val" | sed -E 's#^[a-zA-Z][a-zA-Z0-9+.-]*://([^/:]*).*#\1#')"
  elif [[ "$key" =~ $endpoint_key ]]; then
    host="${val%%[:/]*}"
  else
    printf 'other\n%s\n' "$val"; return
  fi
  # a host with no dot and not an IP (a Docker service name) or a loopback address lives inside its own network
  if [[ "$host" == localhost || "$host" == 127.* || "$host" == "::1" || "$host" != *.* ]]; then printf 'internal\n%s\n' "$val"; else printf 'endpoint\n%s\n' "$val"; fi
}

fingerprint_env() { # container
  docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1" | while IFS= read -r line; do
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"; val="${line#*=}"
    [[ "$key" =~ $interesting ]] || continue
    [[ "$key" =~ $expected_equal ]] && continue
    [[ -n "$val" ]] || continue
    { read -r cls; read -r cmp; } < <(classify "$key" "$val")
    fp="$(printf '%s|%s|%s' "$salt" "$key" "$cmp" | sha256sum | cut -c1-16)"
    fpv="$(printf '%s|%s' "$salt" "$cmp" | sha256sum | cut -c1-16)"
    printf '%s %s %s %s\n' "$key" "$cls" "$fp" "$fpv"
  done
}

for side in qa prod; do
  if [[ "$side" == qa ]]; then names=("${qa[@]}"); else names=("${prod[@]}"); fi
  : >"$tmp/$side"
  for name in "${names[@]}"; do fingerprint_env "$name" >>"$tmp/$side"; done
  sort -u -o "$tmp/$side" "$tmp/$side"
done

# columns: 1 key, 2 class, 3 fingerprint(key,value), 4 fingerprint(value)
# BLOCK: same key AND same value in a secret or endpoint, or the same secret/endpoint value under different names (a key copied to another variable)
block_names="$( { join -j 3 <(sort -k3 "$tmp/qa") <(sort -k3 "$tmp/prod") | awk '$3 == "secret" || $3 == "endpoint" {print $2}' ;
                  join -j 4 <(sort -k4 "$tmp/qa") <(sort -k4 "$tmp/prod") | awk '$3 == "secret" || $3 == "endpoint" {print $2 "->" $5}' ; } | sort -u)"
# REVIEW: same key and same value in an internal name or a plain setting
review_names="$(join -j 3 <(sort -k3 "$tmp/qa") <(sort -k3 "$tmp/prod") | awk '$3 == "internal" || $3 == "other" {print $2}' | sort -u)"
n_block="$(printf '%s\n' "$block_names" | sed '/^$/d' | wc -l | tr -d ' ')"
n_review="$(printf '%s\n' "$review_names" | sed '/^$/d' | wc -l | tr -d ' ')"
qa_only="$(comm -23 <(awk '{print $1}' "$tmp/qa" | sort -u) <(awk '{print $1}' "$tmp/prod" | sort -u) | wc -l | tr -d ' ')"
echo "QA_CONTAINERS=${#qa[@]} PROD_CONTAINERS=${#prod[@]}"
echo "COMPARED_VARIABLES_QA=$(awk '{print $1}' "$tmp/qa" | sort -u | wc -l | tr -d ' ') COMPARED_VARIABLES_PROD=$(awk '{print $1}' "$tmp/prod" | sort -u | wc -l | tr -d ' ')"
echo "QA_ONLY_VARIABLE_NAMES=$qa_only"
echo "SHARED_SECRET_OR_PUBLIC_ENDPOINT=$n_block"
echo "SHARED_INTERNAL_OR_PLAIN_SETTINGS_FOR_REVIEW=$n_review"
if (( n_review > 0 )); then
  echo 'REVIEW_VARIABLE_NAMES (equal but internal or low-entropy; normal between separate stacks, confirm the networks are separate):'
  printf '%s\n' "$review_names" | sed '/^$/d; s/^/  /'
fi
if (( n_block > 0 )); then
  echo 'SHARED_VARIABLE_NAMES (names only, never values):'
  printf '%s\n' "$block_names" | sed '/^$/d; s/^/  /'
  echo 'RESULT=BLOCKED: QA and production share a secret or a public endpoint'
  echo 'CONCLUSION=NO-GO'
  exit 3
fi
echo 'RESULT=REVIEW_REQUIRED: no common secret or public endpoint among the compared variables'
echo 'LIMITATION=Only Docker environments were compared. It does not prove the data is synthetic, that DNS or the firewall separate the stacks, that secrets are not in files or mounts, or that Auth and Storage are distinct services behind the same names.'
echo 'CONCLUSION=NO-GO'
