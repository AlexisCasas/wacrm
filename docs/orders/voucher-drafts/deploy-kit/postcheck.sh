#!/usr/bin/env bash
# READ-ONLY post-deploy verification. Usage: BACKUP_DIR=<dir with baseline-counts.txt> postcheck.sh
# Exit 0 only when the schema is as expected, history is unchanged and the app is healthy. No secrets printed.
set -uo pipefail
: "${BACKUP_DIR:?set BACKUP_DIR}"
. "$(cd "$(dirname "$0")" && pwd)/log-filter.sh" || { echo "FAIL cannot load log-filter.sh"; exit 2; }
fails=0
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
q() { printf 'begin transaction read only; %s; rollback;' "$1" | docker exec -i -e PGOPTIONS='-c statement_timeout=10s' supabase-db psql -U postgres -d postgres -XqAt -v ON_ERROR_STOP=1 2>&1; }
check drafts_rpcs_present "$(q "select count(*) from pg_proc where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition')")" 4
check rpcs_not_executable_by_browser_roles "$(q "select count(*) from pg_proc p where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition') and (has_function_privilege('anon',p.oid,'EXECUTE') or has_function_privilege('authenticated',p.oid,'EXECUTE'))")" 0
check status_check_allows_drafts "$(q "select (pg_get_constraintdef(oid) like '%draft%' and pg_get_constraintdef(oid) like '%discarded%')::text from pg_constraint where conname='order_documents_status_check'")" true
# history unchanged: every status/event-type count that existed before is >= its baseline, and no draft/discarded row exists yet unless users created some
cur="$(q "select 'order_documents', status, count(*) from public.order_documents group by status union all select 'order_logistics_events', event_type, count(*) from public.order_logistics_events group by event_type union all select 'order_logistics', status, count(*) from public.order_logistics group by status order by 1,2")"
bad=$(awk -F'|' 'NR==FNR{b[$1"|"$2]=$3;next}{c[$1"|"$2]=$3}END{n=0;for(k in b){ if(!(k in c) || c[k]+0 < b[k]+0){print "REGRESSION " k " " b[k] "->" c[k] > "/dev/stderr"; n++}} print n}' "$BACKUP_DIR/baseline-counts.txt" <(echo "$cur"))
check history_not_reduced "$bad" 0
check event_vocabulary_kept "$(q "select count(*) from (select unnest(regexp_matches(pg_get_constraintdef(oid), '''([a-z_0-9]+)''', 'g')) t from pg_constraint where conname='order_logistics_events_type_check') x where t in ('voucher_uploaded','voucher_validated','voucher_rejected','voucher_draft_saved','voucher_draft_submitted','voucher_draft_discarded')")" 6
check order_documents_guard_enabled "$(q "select count(*) from pg_trigger where tgrelid='public.order_documents'::regclass and not tgisinternal and tgenabled<>'O'")" 0
check events_trigger_enabled "$(q "select count(*) from pg_trigger where tgrelid='public.order_logistics_events'::regclass and not tgisinternal and tgenabled<>'O'")" 0
check app_healthy "$(docker inspect -f '{{.State.Health.Status}}' wacrm-app-1 2>/dev/null)" healthy
check app_restarts_zero "$(docker inspect -f '{{.RestartCount}}' wacrm-app-1 2>/dev/null)" 0
check public_readiness "$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 https://crm.globaltechup.com/api/health/ready)" 200
ERR_RE=' 5[0-9][0-9] |Unhandled|TypeError'
logs="$(docker logs --since 10m wacrm-app-1 2>&1)"
errors="$(printf '%s\n' "$logs" | drop_recovered_gateway_retries | grep -cE "$ERR_RE")"
check no_5xx_in_last_10min "$errors" 0
echo "info recovered_gateway_retries_excluded=$(( $(printf '%s\n' "$logs" | grep -cE "$ERR_RE") - errors ))"
echo "app image now: $(docker inspect -f '{{.Config.Image}}' wacrm-app-1)"
echo; if [ $fails -eq 0 ]; then echo "RESULT=PASS at $(date -u +%FT%TZ)"; else echo "RESULT=FAIL: $fails control(s) at $(date -u +%FT%TZ) -> consider rollback (PROCEDIMIENTO.md section 6)"; exit 1; fi
