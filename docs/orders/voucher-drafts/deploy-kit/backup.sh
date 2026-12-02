#!/usr/bin/env bash
# Pre-migration backup of the ONLY tables the drafts migration touches, plus a counts baseline for the post-checks.
# Default is DRY-RUN (prints the plan). --execute writes ONLY under $OUT (mode 600/700). Never prints data or secrets.
# Usage: [OUT=/opt/backups/wacrm/vouchers-camera-<TS>] backup.sh [--execute]
set -uo pipefail
EXECUTE=0; [ "${1:-}" = "--execute" ] && EXECUTE=1
OUT="${OUT:-/opt/backups/wacrm/vouchers-camera-$(date -u +%Y%m%dT%H%M%SZ)}"
q() { printf 'begin transaction read only; %s; rollback;' "$1" | docker exec -i -e PGOPTIONS='-c statement_timeout=30s' supabase-db psql -U postgres -d postgres -XqAt -v ON_ERROR_STOP=1; }
echo "plan: pg_dump (custom format) of public.order_documents, public.order_logistics, public.order_logistics_events + function bodies + counts baseline -> $OUT"
[ $EXECUTE = 1 ] || { echo "DRY-RUN: nothing written. Re-run with --execute."; exit 0; }
umask 077; mkdir -p "$OUT" || exit 1
docker exec supabase-db pg_dump -U postgres -d postgres -Fc -t public.order_documents -t public.order_logistics -t public.order_logistics_events > "$OUT/order-tables.dump" || { echo "FAIL pg_dump"; exit 1; }
docker exec supabase-db pg_restore -l < "$OUT/order-tables.dump" > "$OUT/order-tables.toc" || { echo "FAIL dump is not readable"; exit 1; }
q "select p.proname||E'\n'||pg_get_functiondef(p.oid) from pg_proc p where p.proname in ('order_documents_guard','review_order_document','associate_order_document','register_order_document','order_logistics_lock','order_logistics_actor') order by 1" > "$OUT/function-bodies.sql" 2>/dev/null
q "select 'order_documents', status, count(*) from public.order_documents group by status union all select 'order_logistics_events', event_type, count(*) from public.order_logistics_events group by event_type union all select 'order_logistics', status, count(*) from public.order_logistics group by status order by 1,2" > "$OUT/baseline-counts.txt"
q "select pg_get_constraintdef(oid) from pg_constraint where conname in ('order_documents_status_check','order_documents_voucher_shape','order_logistics_events_type_check') order by conname" > "$OUT/constraints-before.txt"
docker inspect wacrm-app-1 --format 'image={{.Config.Image}} id={{.Image}} started={{.State.StartedAt}}' > "$OUT/live-container.txt"
( cd "$OUT" && sha256sum * > SHA256SUMS ); chmod 600 "$OUT"/*
echo "BACKUP=OK $OUT ($(du -sh "$OUT" | cut -f1)); dump entries: $(grep -c . "$OUT/order-tables.toc")"
echo "Storage bucket order-docs is NOT modified by this release (files are never deleted), so no file backup is required."
