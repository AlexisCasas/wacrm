#!/usr/bin/env bash
# Two connections spend the same grant at once: exactly one gets 'ok'. Disposable database only (the synthetic data stays).
# Usage: <script> <db-url>
set -euo pipefail
DB=${1:?db url}
run() { psql "$DB" -X -At -v ON_ERROR_STOP=1 "$@"; }

args=$(run <<'SQL'
DO $$
DECLARE u uuid := gen_random_uuid(); a uuid; ct uuid; cv uuid := gen_random_uuid(); m uuid := gen_random_uuid(); t uuid := gen_random_uuid();
        n text := (floor(random() * 1000000000)::bigint + 1000000)::text;
BEGIN
  INSERT INTO auth.users(id, email) VALUES (u, 'bsuid-sched-race-' || u || '@example.invalid');
  SELECT account_id INTO a FROM public.profiles WHERE user_id = u;
  SELECT contact_id INTO ct FROM public.resolve_bsuid_contact(a, u, 'PE.race', NULL, NULL, 'race');
  INSERT INTO public.conversations(id, account_id, user_id, contact_id) VALUES (cv, a, u, ct);
  INSERT INTO public.messages(conversation_id, sender_type, content_type, content_text) VALUES (cv, 'customer', 'text', 'hola');
  INSERT INTO public.whatsapp_config(user_id, account_id, phone_number_id, waba_id, access_token) VALUES (u, a, n, n, 'synthetic');
  INSERT INTO public.bsuid_pilot_scopes(account_id, phone_number_id, waba_id, enabled, agents_scheduled_messages_enabled) VALUES (a, n, n, true, true);
  INSERT INTO public.order_scheduled_message_settings(account_id, enabled) VALUES (a, true);
  INSERT INTO public.order_scheduled_messages(id, account_id, contact_id, conversation_id, kind, body, send_at, next_attempt_at, request_key, created_by, updated_by)
    VALUES (m, a, ct, cv, 'text', 'synthetic', now(), now(), gen_random_uuid(), u, u);
  IF public.bsuid_scheduled_authorize(a, m, u, 1) <> 'ok' THEN RAISE EXCEPTION 'not granted'; END IF;
  UPDATE public.order_scheduled_messages SET status = 'sending', claim_token = t, claimed_at = now(), send_started_at = now() WHERE id = m;
  PERFORM set_config('qa.args', format('%L,%L,%L,%L,%L,%L,%L,%L', a, ct, m, cv, t, 'PE.race', 'text', 'synthetic'), false);
END $$;
SELECT current_setting('qa.args');
SQL
)
args=$(printf '%s\n' "$args" | tail -1)
tmp=$(mktemp -d)
# A keeps its spend uncommitted while B asks: B waits for the account lock and then finds it spent.
run -c "begin" -c "select public.bsuid_scheduled_send_check($args)" -c "select pg_sleep(2)" -c "commit" >"$tmp/a" &
sleep 0.5
B=$(run -c "select public.bsuid_scheduled_send_check($args)")
wait
A=$(grep -Evx 'BEGIN|COMMIT' "$tmp/a" | grep . | head -1)
[ "$A $B" = "ok not_authorized" ] || { echo "FAIL: A=$A B=$B"; exit 1; }
echo "BSUID_SCHEDULED_MESSAGES_RACE: PASS"
