#!/usr/bin/env bash
# Two operators incorporating the same authorized list at the same time, while the live detector runs: no incident is ever created twice.
# Disposable database only (it commits synthetic rows).
set -euo pipefail
db_url="${1:-$(supabase status -o env | awk -F= '$1 == "DB_URL" { gsub(/"/, "", $2); print $2 }')}"
[[ "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || { echo "refusing a database that is not local"; exit 1; }
q() { psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }

psql "$db_url" -X -q -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE public.hist_race (acc uuid, sup uuid, items jsonb, sha text);
DO $$
DECLARE u uuid := gen_random_uuid(); a uuid; i int; o uuid; c uuid; v uuid;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'hist-race@example.invalid');
  SELECT account_id INTO a FROM profiles WHERE user_id = u;
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = u;
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (a, TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO order_payment_settings (account_id, order_payments_enabled, balance_trusted_since) VALUES (a, TRUE, '2026-06-01Z');
  INSERT INTO logistics_incident_settings (account_id, enabled, detect_from) VALUES (a, TRUE, '2026-01-01Z');
  INSERT INTO logistics_incident_rules (account_id, type_code, enabled) VALUES (a, 'AUD-14', TRUE);
  FOR i IN 1..120 LOOP
    o := gen_random_uuid(); c := gen_random_uuid(); v := gen_random_uuid();
    INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c, u, a, '5191' || lpad(i::text, 8, '0'), 'RACE ' || i);
    INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v, u, a, c);
    INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, dni, phone, product, quantity, price, destination, department,
                                     seller_name, confirmed_by_name, request_key, delivery_status, confirmed_at)
      VALUES (o, a, v, 'RACE ' || i, '12345678', '900000000', 'Prod', 1, 10, 'Lima', 'Lima', 'S', 'S', 'RACE-' || i, 'held', '2026-07-01Z');
    INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (o, a, '2026-07-03Z', 'synthetic');
  END LOOP;
  INSERT INTO hist_race (acc, sup, items)
    SELECT a, u, jsonb_agg(jsonb_build_object('type_code', type_code, 'subject_kind', subject_kind, 'subject_id', subject_id, 'cause_key', cause_key))
      FROM logistics_history_findings(a) WHERE incorporable AND classification = 'confirmed_pending';
  UPDATE hist_race SET sha = logistics_history_manifest_sha256(items);
END $$;
SQL

incidents() { q "SELECT concat_ws(',', count(*), count(DISTINCT subject_id)) FROM logistics_incidents WHERE account_id = (SELECT acc FROM hist_race)"; }
manifest=$(mktemp); trap 'rm -f "$manifest"' EXIT
q "SELECT items FROM hist_race" >"$manifest"
incorporate() { PSQL="psql $db_url" bash "$(dirname "$0")/../../scripts/f3-history/incorporate.sh" "$(q 'SELECT acc FROM hist_race')" "$(q 'SELECT sup FROM hist_race')" "$manifest" "$(q 'SELECT sha FROM hist_race')" "synthetic authorization" "$@"; }

# the operator script: the dry run writes nothing
incorporate >/dev/null
[ "$(incidents)" = "0,0" ] || { echo "FAIL: the dry run wrote incidents: $(incidents)"; exit 1; }
echo "PASS: incorporate.sh dry run wrote nothing"

operator() { for _ in 1 2 3 4 5 6; do q "SELECT incorporate_logistics_history(acc, sup, items, sha, 'race', 25) FROM hist_race" >/dev/null; done; }
detector() { for _ in 1 2 3 4 5 6; do q "SELECT run_logistics_detection(acc, 'AUD-14', 30) FROM hist_race" >/dev/null; done; }
operator & p1=$!
incorporate --commit >/dev/null & p2=$!
detector & p3=$!
wait $p1; wait $p2; wait $p3

result=$(incidents)
[ "$result" = "120,120" ] || { echo "FAIL: expected 120 incidents for 120 orders, got $result"; exit 1; }
echo "PASS: 120 incidents, no duplicate, under two operators (one through incorporate.sh) and the live detector"
incorporate --commit | grep -q '"created": 0' || { echo "FAIL: running the script again created something"; exit 1; }
[ "$(incidents)" = "120,120" ] || { echo "FAIL: a second run changed the count"; exit 1; }
echo "PASS: incorporate.sh run again created nothing"
q "DROP TABLE public.hist_race" >/dev/null
