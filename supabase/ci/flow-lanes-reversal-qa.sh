#!/usr/bin/env bash
# The reversal on a disposable database with the global index already dropped: it refuses, touches nothing, and only passes
# once a person has resolved every case. Usage: flow-lanes-reversal-qa.sh <db url>
set -euo pipefail
url="$1"
sql() { psql "$url" -X -q -At -v ON_ERROR_STOP=1 "$@"; }
U=a9000000-0000-4000-8000-000000000001; F=a9000000-0000-4000-8000-000000000002; C=a9000000-0000-4000-8000-000000000003; D=a9000000-0000-4000-8000-000000000004
sql -c "insert into auth.users (id, email) values ('$U', 'restore@example.invalid')"
A="$(sql -c "select account_id from profiles where user_id='$U'")"
sql -c "insert into flows (id, user_id, account_id, name, status, trigger_type) values ('$F','$U','$A','R','draft','manual');
        insert into contacts (id, user_id, account_id, phone, name) values ('$C','$U','$A','+51987650007','S'), ('$D','$U','$A','+51987650008','T');
        insert into account_flow_followup_settings (account_id, mode) values ('$A','on');
        insert into flow_runs (flow_id, user_id, account_id, contact_id, status, lane) select '$F','$U','$A','$C','active', l from unnest(array['main','follow_up','reminder']) l;
        insert into flow_inbound_queue (account_id, contact_id, message_wamid, input, state, review_reason) values ('$A','$C','wamid.rev','{\"x\":1}','review','ai_outcome_unknown');"
snapshot() { sql -c "select coalesce(string_agg(lane || ':' || status || ':' || coalesce(end_reason,''), ' ' order by lane), '') from flow_runs where contact_id='$C'"; }
refused() { if out="$(psql "$url" -X -f supabase/release/flow-lanes-index-restore.sql 2>&1)"; then echo "FAIL: accepted while $1"; exit 1; fi; grep -q "$2" <<<"$out" || { echo "$out"; exit 1; }; }
before="$(snapshot)"
refused "an account is on" 'switch every account'
sql -c "update account_flow_followup_settings set mode='draining' where account_id='$A'"
# draining: no new incompatible run for that contact; a contact without one can still start
if sql -c "insert into flow_runs (flow_id, user_id, account_id, contact_id, status) values ('$F','$U','$A','$C','active')" 2>/dev/null; then echo 'FAIL: draining accepted a second run'; exit 1; fi
sql -c "insert into flow_runs (flow_id, user_id, account_id, contact_id, status) values ('$F','$U','$A','$D','active')"
refused "runs coexist" 'more than one active run'
report="$(sql -f supabase/release/flow-lanes-reversal-check.sql)"
grep -q '\*\*\*0007' <<<"$report"; ! grep -q '51987650007' <<<"$report"
[ "$(snapshot)" = "$before" ] || { echo "FAIL: the refused restore changed runs: $(snapshot)"; exit 1; }
# a person resolves: stops the follow-up and the reminder (the explicit buttons), then looks at the held message
sql -c "update flow_runs set status='paused_by_agent', ended_at=now(), end_reason='followup_stopped' where contact_id='$C' and lane <> 'main'"
refused "a result is unseen" 'unknown result'
sql -c "update flow_inbound_queue set reviewed_at=now() where message_wamid='wamid.rev'"
psql "$url" -X -q -v ON_ERROR_STOP=1 -f supabase/release/flow-lanes-index-restore.sql >/dev/null
[ "$(sql -c "select to_regclass('public.idx_one_active_run_per_contact') is not null")" = t ]
[ "$(sql -c "select input->>'x' from flow_inbound_queue where message_wamid='wamid.rev'")" = 1 ]
psql "$url" -X -f supabase/release/flow-lanes-old-image-check.sql 2>&1 | grep -q 'FLOW_LANES_OLD_IMAGE: SAFE'
sql -c "delete from flow_runs where contact_id in ('$C','$D'); delete from flow_inbound_queue where account_id='$A'; delete from account_flow_followup_settings where account_id='$A';"
echo FLOW_LANES_REVERSAL: ALL PASS
