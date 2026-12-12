#!/usr/bin/env bash
# D04 race on a DISPOSABLE local database only: two people hold the same recovered unit at once. Exactly one may win.
set -euo pipefail
db_url="$(supabase status -o env | awk -F= '$1 == "DB_URL" { gsub(/"/, "", $2); print $2 }')"
[[ "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || { echo "non-loopback database prohibited"; exit 1; }
q() { psql "$db_url" -X -q -At -v ON_ERROR_STOP=1 "$@"; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

read -r acc sup unit < <(q -F ' ' <<'SQL'
CREATE TEMP TABLE r (u uuid, a uuid, n uuid);
DO $$
DECLARE u uuid := gen_random_uuid(); a uuid; o uuid := gen_random_uuid(); c uuid := gen_random_uuid(); v uuid := gen_random_uuid();
        k uuid := gen_random_uuid(); rc uuid := gen_random_uuid(); n uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'ru-race-' || u || '@example.invalid');
  SELECT account_id INTO a FROM public.profiles WHERE user_id = u;
  UPDATE public.profiles SET operational_role = 'supervisor' WHERE user_id = u;
  INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (a, TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO public.non_pickup_case_settings (account_id, enabled) VALUES (a, TRUE);
  INSERT INTO public.non_pickup_unit_settings (account_id, enabled) VALUES (a, TRUE);
  INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES (c, u, a, '5199933' || floor(random() * 1e5)::int, 'race');
  INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v, u, a, c);
  INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination,
      seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (o, a, v, 'Race', '900000000', 'Sintetico', 1, 100, 'Lima', 'V', 'V', 'RU-race-' || o, 'held');
  INSERT INTO public.non_pickup_cases (id, account_id, order_id, guide_hash, guide_masked, arrival_date, arrival_basis, management_status)
    VALUES (k, a, o, 'h-race', '***1', current_date - 35, 'calendar_date', 'returned');
  INSERT INTO public.non_pickup_return_receipts (id, account_id, case_id, order_id, storage_path, sha256, mime_type, size_bytes,
      parcel_condition, received_by, received_by_name)
    VALUES (rc, a, k, o, 'account-' || a || '/orders/' || o || '/return-receipts/' || rc || '/r.png', repeat('b', 64), 'image/png', 10,
            'intact', u, 'Sup');
  INSERT INTO public.non_pickup_recovered_units (id, account_id, case_id, order_id, receipt_id, status, product_matches, unit_condition,
      product_name, unit_price)
    VALUES (n, a, k, o, rc, 'available', TRUE, 'intact', 'Sintetico', 100);
  INSERT INTO r VALUES (u, a, n);
END $$;
SELECT a, u, n FROM r;
SQL
)

hold() { q -c "SELECT public.set_non_pickup_unit_reservation('$acc','$sup','$unit','$1',1,'reserve','race','$2',24)" >"$tmp/$1" 2>&1; }
hold race-hold-a buyer-a & hold race-hold-b buyer-b & wait
won=$(cat "$tmp"/race-hold-* | grep -c '"ok": true' || true)
held=$(q -c "SELECT count(*) FROM public.non_pickup_unit_reservations WHERE unit_id = '$unit' AND status = 'held'")
[[ "$won" == 1 && "$held" == 1 ]] || { echo "hold race failed: won=$won held=$held"; cat "$tmp"/race-hold-*; exit 1; }
echo "RU_RACE_HOLD=PASS"

# The original customer reappears while someone is proposing: the proposal waits for it and is refused.
version=$(q -c "SELECT row_version FROM public.non_pickup_recovered_units WHERE id = '$unit'")
case_id=$(q -c "SELECT case_id FROM public.non_pickup_recovered_units WHERE id = '$unit'")
PGAPPNAME=ru_back psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 >"$tmp/back" <<SQL &
BEGIN;
SELECT public.record_non_pickup_customer_return('$acc','$sup','$case_id','race-back-0001','reappeared','race');
\o /dev/null
SELECT pg_sleep(3);
COMMIT;
SQL
back=$!
for _ in $(seq 1 100); do
  [[ "$(q -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='ru_back' AND wait_event='PgSleep'")" == 1 ]] && break
  sleep 0.1
done
proposal=$(q -c "SELECT public.save_non_pickup_resale_proposal('$acc','$sup','$unit','race-prop-0001',$version,90,'[]',NULL,'race')")
wait "$back"
[[ "$proposal" == *'original_customer_returned'* ]] || { echo "reappearance race failed: $proposal"; exit 1; }
[[ "$(q -c "SELECT count(*) FROM public.non_pickup_resale_proposals WHERE unit_id = '$unit'")" == 0 ]] || { echo "a proposal slipped in"; exit 1; }
echo "RU_RACE_REAPPEARANCE=PASS"

# One parcel with two products: two people inspect the SAME piece at once (one piece row), then hold two DIFFERENT pieces at once (both win).
read -r acc2 logi kase < <(q -F ' ' <<'SQL'
CREATE TEMP TABLE r (a uuid, u uuid, k uuid);
DO $$
DECLARE u uuid := gen_random_uuid(); a uuid; o uuid := gen_random_uuid(); c uuid := gen_random_uuid(); v uuid := gen_random_uuid();
        k uuid := gen_random_uuid(); rc uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'ru-pieces-' || u || '@example.invalid');
  SELECT account_id INTO a FROM public.profiles WHERE user_id = u;
  UPDATE public.profiles SET operational_role = 'logistics' WHERE user_id = u;
  INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (a, TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO public.non_pickup_case_settings (account_id, enabled) VALUES (a, TRUE);
  INSERT INTO public.non_pickup_unit_settings (account_id, enabled) VALUES (a, TRUE);
  INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES (c, u, a, '5199932' || floor(random() * 1e5)::int, 'race');
  INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v, u, a, c);
  INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination,
      seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (o, a, v, 'Race', '900000000', 'A y B', 2, 80, 'Lima', 'V', 'V', 'RU-pieces-' || o, 'held');
  INSERT INTO public.order_confirmation_items (order_id, account_id, line_number, product_name, quantity, unit_price)
    VALUES (o, a, 1, 'Producto A', 1, 30), (o, a, 2, 'Producto B', 1, 50);
  INSERT INTO public.non_pickup_cases (id, account_id, order_id, guide_hash, guide_masked, arrival_date, arrival_basis, management_status)
    VALUES (k, a, o, 'h-pieces', '***1', current_date - 35, 'calendar_date', 'returned');
  INSERT INTO public.non_pickup_return_receipts (id, account_id, case_id, order_id, storage_path, sha256, mime_type, size_bytes,
      parcel_condition, received_by, received_by_name)
    VALUES (rc, a, k, o, 'account-' || a || '/orders/' || o || '/return-receipts/' || rc || '/r.png', repeat('c', 64), 'image/png', 10,
            'intact', u, 'Logi');
  INSERT INTO r VALUES (a, u, k);
END $$;
SELECT a, u, k FROM r;
SQL
)
inspect() { q -c "SELECT public.verify_non_pickup_unit('$acc2','$logi','$kase','$1',0,TRUE,'intact','race',$2,1)" >"$tmp/$1" 2>&1; }
inspect race-insp-a 1 & inspect race-insp-b 1 & wait
won=$(cat "$tmp"/race-insp-* | grep -c '"ok": true' || true)
rows=$(q -c "SELECT count(*) FROM public.non_pickup_recovered_units WHERE case_id = '$kase'")
[[ "$won" == 1 && "$rows" == 1 ]] || { echo "inspection race failed: won=$won rows=$rows"; cat "$tmp"/race-insp-*; exit 1; }
echo "RU_RACE_INSPECT_PIECE=PASS"
inspect race-insp-c 2
one=$(q -c "SELECT id FROM public.non_pickup_recovered_units WHERE case_id = '$kase' AND line_number = 1")
two=$(q -c "SELECT id FROM public.non_pickup_recovered_units WHERE case_id = '$kase' AND line_number = 2")
take() { q -c "SELECT public.set_non_pickup_unit_reservation('$acc2','$logi','$1','$2',1,'reserve','race','buyer',24)" >"$tmp/$2" 2>&1; }
take "$one" race-take-1 & take "$two" race-take-2 & wait
[[ "$(cat "$tmp"/race-take-* | grep -c '"ok": true' || true)" == 2 ]] || { echo "two pieces were not held independently"; cat "$tmp"/race-take-*; exit 1; }
echo "RU_RACE_TWO_PIECES=PASS"
