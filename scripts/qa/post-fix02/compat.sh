#!/usr/bin/env bash
# POST-FIX-02 schema compatibility on a DISPOSABLE loopback Supabase (never production).
# cwd = the PRODUCTION-code worktree (a3aab7a1) whose supabase is running; HEAD_DIR = this checkout.
set -euo pipefail
: "${HEAD_DIR:?HEAD_DIR required}"
URL="$(bash "$HEAD_DIR/scripts/qa/voucher-drafts/db-url.sh")"
M1="$HEAD_DIR/supabase/migrations/20261226000000_quick_reply_payment_marker.sql"
M2="$HEAD_DIR/supabase/migrations/20261226000001_payment_pending_owner_admin_visibility.sql"
R1="$HEAD_DIR/supabase/release/post-fix02-quick-reply-marker-rollback.sql"
R2="$HEAD_DIR/supabase/release/post-fix02-payment-visibility-rollback.sql"
OUT="${COMPAT_OUT:-${RUNNER_TEMP:-.}/compat-out}"; mkdir -p "$OUT"
QA_ACC='00000000-0000-4000-8000-0000000000a1'
prod_psql() { PGOPTIONS='-c lock_timeout=3s -c statement_timeout=60s' psql "$URL" -X -q -v ON_ERROR_STOP=1 "$@"; }
ms() { echo $(( ( $(date +%s%N) - $1 ) / 1000000 )); }
snap() {
  psql "$URL" -X -At -v ON_ERROR_STOP=1 -c "
    SELECT p.proname||'('||pg_get_function_identity_arguments(p.oid)||') -> '||pg_get_function_result(p.oid)||' secdef='||p.prosecdef
           ||' acl='||coalesce(p.proacl::text,'')||' cfg='||coalesce(p.proconfig::text,'')||' body='||md5(p.prosrc)
    FROM pg_proc p WHERE p.pronamespace='public'::regnamespace
      AND p.proname IN ('can_view_commercial_payment_pending','quick_replies_guard_payment_marker') ORDER BY 1;
    SELECT 'col '||column_name||' '||data_type||' '||is_nullable||' '||coalesce(column_default,'') FROM information_schema.columns
      WHERE table_schema='public' AND table_name='quick_replies' ORDER BY ordinal_position;
    SELECT 'con '||conname FROM pg_constraint WHERE conrelid='public.quick_replies'::regclass ORDER BY 1;
    SELECT 'trg '||tgname FROM pg_trigger WHERE tgrelid='public.quick_replies'::regclass AND NOT tgisinternal ORDER BY 1;" > "$1"
}
case "${1:?step}" in
  baseline)
    snap "$OUT/snap-base.txt"; cat "$OUT/snap-base.txt"
    grep -q 'mark_payment_pending' "$OUT/snap-base.txt" && { echo 'POST-FIX-02 already applied to the baseline' >&2; exit 1; } || true
    # the PRODUCTION-code way of writing a quick reply (no mark_payment_pending in the column list)
    psql "$URL" -X -q -v ON_ERROR_STOP=1 <<SQL
SET session_replication_role = replica;
INSERT INTO public.quick_replies (account_id, user_id, title, content_text, kind)
SELECT '$QA_ACC', gen_random_uuid(), 'qa-compat-old-code', 'texto', 'text';
SQL
    echo 'old-code insert works on the baseline' ;;
  migrate)
    for f in "$M1" "$M2"; do t=$(date +%s%N); prod_psql -f "$f"; echo "applied $(basename "$f") in $(ms "$t") ms"; done
    snap "$OUT/snap-new.txt"; cat "$OUT/snap-new.txt"
    grep -q 'col mark_payment_pending boolean NO false' "$OUT/snap-new.txt" || { echo 'column missing/not default false' >&2; exit 1; }
    diff <(grep '^can_view' "$OUT/snap-base.txt" | sed -E 's/ body=.*//') <(grep '^can_view' "$OUT/snap-new.txt" | sed -E 's/ body=.*//') >&2 || { echo 'COMPAT CHECK FAILED' >&2; exit 1; }; echo 'can_view_commercial_payment_pending: signature, result, grants and config unchanged (body replaced on purpose)' ;;
  oldcode) # production code's statements against the NEW schema
    psql "$URL" -X -q -v ON_ERROR_STOP=1 <<SQL
SET session_replication_role = replica;
INSERT INTO public.quick_replies (account_id, user_id, title, content_text, kind) SELECT '$QA_ACC', gen_random_uuid(), 'qa-compat-old-code-2','texto','text';
UPDATE public.quick_replies SET content_text='editado' WHERE title='qa-compat-old-code';
SELECT count(*) FROM public.quick_replies WHERE title LIKE 'qa-compat-old-code%' AND mark_payment_pending = false;
SQL
    n=$(psql "$URL" -X -At -c "SELECT count(*) FROM public.quick_replies WHERE title LIKE 'qa-compat-old-code%' AND NOT mark_payment_pending")
    [ "$n" = 2 ] || { echo "expected 2 unflagged rows, got $n" >&2; exit 1; }
    echo 'OLD CODE statements (insert/update without the column) work on the new schema; rows default to unflagged' ;;
  rerun)
    for i in 1 2; do for f in "$M1" "$M2"; do t=$(date +%s%N); prod_psql -f "$f"; echo "re-applied $(basename "$f") (#$i) in $(ms "$t") ms"; done; done
    snap "$OUT/snap-rerun.txt"; diff "$OUT/snap-new.txt" "$OUT/snap-rerun.txt" >&2 || { echo 'COMPAT CHECK FAILED' >&2; exit 1; }; echo 'RE-EXECUTION IS IDEMPOTENT' ;;
  rollback-refusal) # a flagged quick reply must make the recovery refuse and change nothing
    psql "$URL" -X -q -v ON_ERROR_STOP=1 -c "SET session_replication_role = replica; UPDATE public.quick_replies SET mark_payment_pending=true WHERE title='qa-compat-old-code';"
    set +e; err="$(prod_psql -f "$R1" 2>&1)"; rc=$?; set -e
    [ "$rc" != 0 ] && echo "$err" | grep -q POSTFIX02_ROLLBACK_REFUSED || { echo "rollback did not refuse: $err" >&2; exit 1; }
    snap "$OUT/snap-refused.txt"; diff "$OUT/snap-new.txt" "$OUT/snap-refused.txt" >&2 || { echo 'COMPAT CHECK FAILED' >&2; exit 1; }; echo 'ROLLBACK REFUSED, NOTHING CHANGED'
    psql "$URL" -X -q -c "UPDATE public.quick_replies SET mark_payment_pending=false WHERE title='qa-compat-old-code';" ;;
  rollback)
    for f in "$R1" "$R2"; do t=$(date +%s%N); prod_psql -f "$f"; echo "recovery $(basename "$f") applied in $(ms "$t") ms"; done
    snap "$OUT/snap-rolled.txt"
    diff "$OUT/snap-base.txt" "$OUT/snap-rolled.txt" >&2 || { echo 'COMPAT CHECK FAILED' >&2; exit 1; }; echo 'RECOVERY RESTORES FUNCTION (body hash), GRANTS, COLUMNS, CONSTRAINTS AND TRIGGERS EXACTLY'
    prod_psql -f "$R1"; prod_psql -f "$R2"; echo 'recovery SQL is re-executable' ;;
  cleanup)
    psql "$URL" -X -q -c "SET session_replication_role = replica; DELETE FROM public.quick_replies WHERE title LIKE 'qa-compat-old-code%';" ;;
  *) echo unknown step >&2; exit 2 ;;
esac
