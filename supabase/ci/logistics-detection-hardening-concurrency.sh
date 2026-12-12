#!/usr/bin/env bash
# Fase 3 · F3-01B: real races between INDEPENDENT PostgreSQL sessions: detector against detector and detector against a person.
# Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "LOGISTICS_DETECTION_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3b10000-0000-4000-8000-000000000001"
d1="f3b10000-0000-4000-8000-0000000000d1"
d2="f3b10000-0000-4000-8000-0000000000d2"
d3="f3b10000-0000-4000-8000-0000000000d3"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','det-race-hardening@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.logistics_incident_settings (account_id, enabled, detect_from) VALUES ('$account', TRUE, '2020-01-01T00:00:00Z');
   INSERT INTO public.logistics_incident_rules (account_id, type_code, enabled) VALUES ('$account', 'AUD-03', TRUE)"

voucher() { # id
  q "INSERT INTO public.order_documents (id, account_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by, ocr_status, ocr_attempts, ocr_error_code)
     VALUES ('$1','$account','voucher','pending_review','pending','race-$1','account-$account/orders/unassigned/vouchers/$1/v.pdf','v.pdf','application/pdf',10,
             encode(sha256(convert_to('$1','UTF8')),'hex'),'upload','$sup','failed',1,'ocr_timeout')"
}
detect="SELECT public.run_logistics_detection('$account','AUD-03')::text"
human() { # request_key document
  echo "SELECT public.create_logistics_incident('$account','$sup','$1','AUD-03','document','$2')::text"
}
active() { q "SELECT count(*) FROM public.logistics_incidents WHERE account_id='$account' AND subject_id='$1' AND status <> 'resolved'"; }

# race NAME SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock, then both must end without error.
race() {
  local name="$1" a="$2" b="$3" waited=0
  PGAPPNAME="det_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='det_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="det_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='det_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored"
  [[ "$waited" == "1" ]] || fail "$name: session B did not overlap with A, the race was not exercised"
  echo "PASS $name: overlapped and both sessions ended"
}

field() { q "SELECT (\$j\$$(head -n1 "$tmp/$1")\$j\$::jsonb) ->> '$2'"; }
expect() { [[ "$2" == "$3" ]] || fail "$1: got [$2] expected [$3]"; echo "PASS $1"; }

voucher "$d1"
race two_detectors "$detect" "$detect"
expect "first detector creates" "$(field a created)" "1"
expect "second detector creates nothing" "$(field b created)" "0"
expect "one active incident" "$(active "$d1")" "1"

voucher "$d2"
race person_then_detector "$(human race-h2 "$d2")" "$detect"
expect "the person creates" "$(field a created)" "true"
expect "the detector links instead of creating" "$(field b linked)" "1"
expect "one active incident for the person's cause" "$(active "$d2")" "1"

voucher "$d3"
race detector_then_person "$detect" "$(human race-h3 "$d3")"
expect "the detector creates" "$(field a created)" "1"
expect "the person finds it active" "$(field b created)" "false"
expect "one active incident for the detector's cause" "$(active "$d3")" "1"

# resolved by a person, then a new failed attempt: two detectors reopen it exactly once
incident="$(q "SELECT id FROM public.logistics_incidents WHERE account_id='$account' AND subject_id='$d1'")"
q "SELECT public.assign_logistics_incident('$account','$sup','race-assign','$incident',1,'$sup')"
q "SELECT public.resolve_logistics_incident('$account','$sup','race-resolve','$incident',2,'handled')"
q "UPDATE public.order_documents SET ocr_attempts = 2 WHERE id='$d1'"
race two_reopeners "$detect" "$detect"
expect "first detector reopens" "$(field a reopened)" "1"
expect "second detector does not" "$(field b reopened)" "0"
expect "reopened exactly once" "$(q "SELECT status || ':' || reopen_count FROM public.logistics_incidents WHERE id='$incident'")" "detected:1"

# a person resolves at the very moment the detector sees a NEW failed attempt: the new instance must not be swallowed
third="$(q "SELECT id FROM public.logistics_incidents WHERE account_id='$account' AND subject_id='$d3'")"
q "SELECT public.assign_logistics_incident('$account','$sup','race-assign3','$third',1,'$sup')"
q "UPDATE public.order_documents SET ocr_attempts = 2 WHERE id='$d3'"
race resolve_vs_detector "SELECT public.resolve_logistics_incident('$account','$sup','race-resolve3','$third',2,'handled')::text" "$detect"
expect "the resolution is accepted" "$(field a ok)" "true"
expect "the detector waits and reopens" "$(field b reopened)" "1"
expect "the new instance is open" "$(q "SELECT status || ':' || reopen_count FROM public.logistics_incidents WHERE id='$third'")" "detected:1"

echo "LOGISTICS_DETECTION_CONCURRENCY=PASS"
