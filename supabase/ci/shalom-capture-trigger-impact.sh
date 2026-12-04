#!/usr/bin/env bash
# Fase 3 · F3-02A: REPORT-ONLY measurement of what the arrival-capture trigger (order_shipments_capture_arrival) adds to a write on order_shipments.
# It compares the SAME statements with the trigger disabled and enabled, on a DISPOSABLE local Supabase (GitHub Actions) with SYNTHETIC rows. It asserts
# nothing about speed (a threshold on a shared runner would be a flaky test); it prints numbers and fails only if the fixture or the semantics break.
# Never point this at a VPS, a restored backup of real data, or Supabase Cloud: it creates thousands of rows and disables a trigger.
set -euo pipefail

fail() { echo "SHALOM_CAPTURE_TRIGGER_IMPACT=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"
n="${F3_BENCH_ROWS:-3000}"
rounds="${F3_BENCH_ROUNDS:-5}"

psql "$db_url" -X -v ON_ERROR_STOP=1 -q -v n="$n" -v rounds="$rounds" <<'SQL'
\set QUIET on
-- psql does not interpolate variables inside a dollar-quoted body: hand them over as session settings
SELECT set_config('f3bench.n', :'n', false), set_config('f3bench.rounds', :'rounds', false) \gset
CREATE TEMP TABLE bench_result (phase TEXT, trigger_state TEXT, round INTEGER, ms NUMERIC);

DO $bench$
DECLARE
  n INTEGER := current_setting('f3bench.n')::int;
  rounds INTEGER := current_setting('f3bench.rounds')::int;
  v_user UUID := 'f3b00000-0000-4000-8000-000000000001';
  v_account UUID;
  t0 TIMESTAMPTZ;
  r INTEGER;
  st TEXT;
  v_arrivals BIGINT;
  v_failures BIGINT;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_user, 'f3-bench@example.invalid');
  SELECT account_id INTO v_account FROM public.profiles WHERE user_id = v_user;
  IF v_account IS NULL THEN RAISE EXCEPTION 'no fixture account'; END IF;
  INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (v_account, TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES (v_account, TRUE);

  INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
  SELECT ('f3b10000-0000-4000-8000-' || lpad(to_hex(i), 12, '0'))::uuid, v_account, 'bench', '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'BENCH-' || i, 'held'
    FROM generate_series(1, 2 * n) i;

  -- INSERT phase: shipments that arrive at the destination (the trigger writes one arrival per row), trigger disabled first, then enabled
  FOREACH st IN ARRAY ARRAY['disabled', 'enabled'] LOOP
    IF st = 'disabled' THEN ALTER TABLE public.order_shipments DISABLE TRIGGER order_shipments_capture_arrival;
    ELSE ALTER TABLE public.order_shipments ENABLE TRIGGER order_shipments_capture_arrival; END IF;
    t0 := clock_timestamp();
    INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, destination_episode,
                                        destination_entered_at, destination_entered_source, last_raw, last_success_at, created_by)
    SELECT ('f3b10000-0000-4000-8000-' || lpad(to_hex(i), 12, '0'))::uuid, v_account, lpad(i::text, 8, '0'), 'AB12', 'at_destination', 'active', 1,
           date_trunc('second', now() - interval '3 days'), 'shalom', jsonb_build_object('destino_fecha', to_char(now() - interval '3 days', 'YYYY-MM-DD')), now(), v_user
      FROM generate_series(CASE WHEN st = 'disabled' THEN 1 ELSE n + 1 END, CASE WHEN st = 'disabled' THEN n ELSE 2 * n END) i;
    INSERT INTO bench_result VALUES ('insert_at_destination', st, 1, extract(epoch FROM clock_timestamp() - t0) * 1000);
  END LOOP;

  SELECT count(*) INTO v_arrivals FROM public.order_shipment_arrivals WHERE account_id = v_account;
  IF v_arrivals <> n THEN RAISE EXCEPTION 'expected % arrivals (only the enabled half), got %', n, v_arrivals; END IF;

  -- UPDATE phases over the rows that already have their arrival (the second half, inserted with the trigger enabled), all with the same statements
  FOR r IN 1..rounds LOOP
    FOREACH st IN ARRAY ARRAY['disabled', 'enabled'] LOOP
      IF st = 'disabled' THEN ALTER TABLE public.order_shipments DISABLE TRIGGER order_shipments_capture_arrival;
      ELSE ALTER TABLE public.order_shipments ENABLE TRIGGER order_shipments_capture_arrival; END IF;

      -- (a) a column the trigger listens to, value unchanged: the trigger fires and finds the arrival (ON CONFLICT DO NOTHING path)
      t0 := clock_timestamp();
      UPDATE public.order_shipments SET destination_entered_at = destination_entered_at WHERE account_id = v_account AND destination_episode = 1 AND tracking_number::int > n;
      INSERT INTO bench_result VALUES ('update_listened_column_arrival_exists', st, r, extract(epoch FROM clock_timestamp() - t0) * 1000);

      -- (b) a column the trigger does not listen to (the usual Shalom poll result): the trigger does not fire
      t0 := clock_timestamp();
      UPDATE public.order_shipments SET last_success_at = now() WHERE account_id = v_account AND destination_episode = 1 AND tracking_number::int > n;
      INSERT INTO bench_result VALUES ('update_other_column', st, r, extract(epoch FROM clock_timestamp() - t0) * 1000);
    END LOOP;
  END LOOP;
  ALTER TABLE public.order_shipments ENABLE TRIGGER order_shipments_capture_arrival;

  SELECT count(*) INTO v_arrivals FROM public.order_shipment_arrivals WHERE account_id = v_account;
  SELECT count(*) INTO v_failures FROM public.order_shipment_arrival_capture_failures WHERE account_id = v_account;
  IF v_arrivals <> n OR v_failures <> 0 THEN RAISE EXCEPTION 'the updates changed the arrivals (% rows) or recorded failures (%)', v_arrivals, v_failures; END IF;
  RAISE NOTICE 'fixture rows: % shipments in the account, % arrivals, % failures', 2 * n, v_arrivals, v_failures;
END
$bench$;

\echo '--- per phase (milliseconds for the whole statement over the rows, median of the rounds) and microseconds per row'
SELECT phase, trigger_state, count(*) AS samples,
       round((percentile_cont(0.5) WITHIN GROUP (ORDER BY ms))::numeric, 1) AS median_ms,
       round((percentile_cont(0.5) WITHIN GROUP (ORDER BY ms) * 1000 / :n)::numeric, 1) AS median_us_per_row
  FROM bench_result GROUP BY phase, trigger_state ORDER BY phase, trigger_state;
\echo '--- trigger overhead = enabled / disabled for the same statement'
SELECT e.phase,
       round((e.m / NULLIF(d.m, 0))::numeric, 2) AS enabled_over_disabled
  FROM (SELECT phase, percentile_cont(0.5) WITHIN GROUP (ORDER BY ms) AS m FROM bench_result WHERE trigger_state = 'enabled' GROUP BY phase) e
  JOIN (SELECT phase, percentile_cont(0.5) WITHIN GROUP (ORDER BY ms) AS m FROM bench_result WHERE trigger_state = 'disabled' GROUP BY phase) d USING (phase)
 ORDER BY e.phase;
SQL

# the synthetic account and its rows stay in the disposable database, which is destroyed with the runner
echo "SHALOM_CAPTURE_TRIGGER_IMPACT=PASS (report only, synthetic rows: $n, rounds: $rounds)"
