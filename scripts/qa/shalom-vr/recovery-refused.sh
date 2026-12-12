#!/usr/bin/env bash
# DISPOSABLE database, after the browser matrix left real (synthetic) replacements: recovery must refuse and change nothing.
set -euo pipefail
db="$(bash scripts/qa/voucher-drafts/db-url.sh)"
admin="${db/\/\/postgres:/\/\/supabase_admin:}"
state() { psql "$db" -X -qAt -f scripts/qa/shalom-vr/fingerprint.sql | LC_ALL=C sort | md5sum
  psql "$db" -X -qAt -c "SELECT count(*) FROM public.order_voucher_replacement_activations"; }
before="$(state)"
[ "$(echo "$before" | tail -1)" -gt 0 ] || { echo "no activation in the database: the control proves nothing" >&2; exit 1; }
if out="$(psql "$admin" -X -v ON_ERROR_STOP=1 -q -f supabase/release/shalom-vr-recovery.sql 2>&1)"; then echo "recovery ran over used data" >&2; exit 1; fi
echo "$out" | grep -q vr_recovery_refused
[ "$before" = "$(state)" ]
echo "PASS recovery refused with $(echo "$before" | tail -1) activations present; nothing changed"
