#!/usr/bin/env bash
# WACRM-SHALOM-H1 · historical reconciliation of validated vouchers with Shalom tracking. DRY RUN unless --apply. Calls no provider, sends nothing.
#
#   DATABASE_URL=... reconcile.sh --account <uuid> --actor <supervisor user uuid> [--apply] [--batch 25] [--max-batches N] [--out run.jsonl]
#
# Output: one JSON line per batch (order id, outcome, document id, MASKED guide) + a totals line. The dry run runs in READ ONLY transactions.
# --apply needs shalom_auto_register_from_voucher = TRUE for the account and is NOT authorized in production before H2.
set -euo pipefail
account="" actor="" apply=false batch=25 max=1000 out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --account) account="${2:-}"; shift 2 ;;
    --actor) actor="${2:-}"; shift 2 ;;
    --apply) apply=true; shift ;;
    --batch) batch="${2:-}"; shift 2 ;;
    --max-batches) max="${2:-}"; shift 2 ;;
    --out) out="${2:-}"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
uuid='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
[[ "$account" =~ $uuid && "$actor" =~ $uuid ]] || { echo "--account and --actor must be uuids" >&2; exit 2; }
[[ "$batch" =~ ^[0-9]+$ && "$max" =~ ^[0-9]+$ ]] || { echo "--batch / --max-batches must be integers" >&2; exit 2; }
: "${DATABASE_URL:?set DATABASE_URL}"
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }
out="${out:-shalom-reconcile-$([[ $apply == true ]] && echo apply || echo dryrun)-$(date -u +%Y%m%dT%H%M%SZ).jsonl}"
umask 077
: >"$out"

after="" n=0
while (( n < max )); do
  readonly_sql=""
  [[ $apply == true ]] || readonly_sql="SET TRANSACTION READ ONLY;"
  after_sql="NULL"
  [[ -z "$after" ]] || after_sql="'$after'::uuid"
  res="$(psql "$DATABASE_URL" -X -q -At -v ON_ERROR_STOP=1 <<SQL
BEGIN;
$readonly_sql
SELECT public.reconcile_shalom_voucher_shipments('$account'::uuid, '$actor'::uuid, $apply, $batch, $after_sql)::text;
COMMIT;
SQL
)"
  [[ "$(jq -r '.ok' <<<"$res")" == true ]] || { echo "refused: $(jq -r '.reason' <<<"$res")" >&2; exit 1; }
  jq -c . <<<"$res" >>"$out"
  n=$((n + 1))
  after="$(jq -r '.next_after // empty' <<<"$res")"
  [[ -n "$after" ]] || break
done

jq -s -c --argjson apply "$apply" --argjson complete "$([[ -z "$after" ]] && echo true || echo false)" '
  {totals: true, applied: $apply, complete: $complete, processed: (map(.processed) | add),
   counts: (reduce (.[].counts | to_entries[]) as $e ({}; .[$e.key] += $e.value))}' "$out" | tee -a "$out"
echo "report: $out" >&2
