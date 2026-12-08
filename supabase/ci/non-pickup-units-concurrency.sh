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
  INSERT INTO public.non_pickup_recovered_units (id, account_id, case_id, order_id, receipt_id, status, product_matches, unit_condition)
    VALUES (n, a, k, o, rc, 'available', TRUE, 'intact');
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
