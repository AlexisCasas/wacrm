#!/usr/bin/env bash
# READ-ONLY historical simulation of one account. Runs the exact query of logistics_history_findings (extracted from the migration, so it
# works before the migration is applied) inside a READ ONLY transaction with a statement timeout, and writes one CSV: ids, codes and dates
# only. No customer name, phone, document number or amount leaves the database.
#
#   scripts/f3-history/simulate.sh <account-uuid> <output.csv> [psql command...]
#   default psql command: docker exec -i supabase-db psql -U postgres -d postgres
set -euo pipefail

account=${1:?account uuid}
out=${2:?output csv}
shift 2
[[ $account =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || { echo "invalid account id" >&2; exit 2; }
psql_cmd=("$@")
[ ${#psql_cmd[@]} -gt 0 ] || psql_cmd=(docker exec -i supabase-db psql -U postgres -d postgres)

here=$(cd "$(dirname "$0")" && pwd)
migration="$here/../../supabase/migrations/20270120000000_logistics_history_audit.sql"
body=$(sed -n '/^-- findings:begin$/,/^-- findings:end$/p' "$migration" \
  | sed -e "s/\bp_account\b/'$account'::uuid/g" -e 's/\bp_now\b/now()/g')
[ -n "$body" ] || { echo "findings query not found in the migration" >&2; exit 1; }

umask 077
{
  echo "\\set ON_ERROR_STOP on"
  echo "BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;"
  echo "SET LOCAL statement_timeout = '30s';"
  echo "SET LOCAL lock_timeout = '2s';"
  echo "COPY ("
  cat <<'SQL'
SELECT f.type_code, f.subject_kind, f.subject_id, f.cause_key, f.order_id, f.classification, f.reason_code, f.incorporable,
       to_char(f.problem_at AT TIME ZONE 'America/Lima', 'YYYY-MM-DD') AS problem_date, f.problem_at_source,
       to_char(o.confirmed_at AT TIME ZONE 'America/Lima', 'YYYY-MM-DD') AS order_date,
       COALESCE(t.default_priority, '') AS priority,
       EXISTS (SELECT 1 FROM public.order_admin_closures c WHERE c.order_id = f.order_id) AS closed_by_advisor,
       EXISTS (SELECT 1 FROM public.logistics_incidents i WHERE i.account_id = o.account_id AND i.type_code = f.type_code
                 AND i.subject_id = f.subject_id AND i.cause_key = f.cause_key) AS already_registered
  FROM (
SQL
  printf '%s\n' "$body"
  cat <<'SQL'
  ) AS f(type_code, subject_kind, subject_id, cause_key, fingerprint, order_id, subject_at, classification, reason_code, incorporable,
         problem_at, problem_at_source, evidence)
  LEFT JOIN public.order_confirmations o ON o.id = f.order_id
  LEFT JOIN public.logistics_incident_types t ON t.code = f.type_code
 ORDER BY f.classification, f.type_code, f.problem_at NULLS LAST, f.subject_id
SQL
  echo ") TO STDOUT WITH (FORMAT csv, HEADER true);"
  echo "ROLLBACK;"
} | "${psql_cmd[@]}" -X -q > "$out"

echo "rows: $(($(wc -l < "$out") - 1))"
