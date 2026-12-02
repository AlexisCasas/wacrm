#!/usr/bin/env bash
# Proves the production PROCEDURE (migration + ROLLBACK.sql executed as the TABLE OWNER, supabase_admin) on a DISPOSABLE local database that mirrors
# production ownership and ACLs (read-only inspection, 2026-12-02): the three logistics tables are owned by supabase_admin; postgres holds arwdDxtm
# through a GRANT (not as owner); service_role has arwdDxtm; authenticated has SELECT; the SECURITY DEFINER functions are owned by postgres.
# Nothing is bypassed: the negative control shows that postgres, as in production, CANNOT run the migration or the rollback ("must be owner").
# Run it AFTER verify-rollback.sh (it leaves the database migrated, then rolled back). Never point it at a real database (db-url.sh refuses non-loopback).
set -euo pipefail
cd "$(dirname "$0")/../../.."
MIG=supabase/migrations/20261219000000_order_voucher_drafts.sql
RB=docs/orders/voucher-drafts/ROLLBACK.sql
PGURL="$(bash scripts/qa/voucher-drafts/db-url.sh)"
DBC="$(docker ps --format '{{.Names}}' | grep -E '^supabase_db_' | head -1)"
[ -n "$DBC" ] || { echo "FAIL no local supabase db container"; exit 1; }
pg() { psql "$PGURL" -X -v ON_ERROR_STOP=1 "$@"; }                                   # as postgres (NOT the owner of the tables in production)
sa() { docker exec -i "$DBC" psql -U supabase_admin -d postgres -X -v ON_ERROR_STOP=1 "$@"; }  # as the table owner, through the container's own local auth
q()  { pg -qAt -c "$1"; }
ok() { echo "PASS $1"; }
app_roles_restricted() { # $1 = label ; application roles must stay restricted
  [ "$(q "select count(*) from pg_proc p where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition') and (has_function_privilege('anon',p.oid,'EXECUTE') or has_function_privilege('authenticated',p.oid,'EXECUTE'))")" = 0 ] || bad "$1: a browser role can execute a draft RPC"
  [ "$(q "select count(*) from pg_proc p where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft') and not has_function_privilege('service_role',p.oid,'EXECUTE')")" = 0 ] || bad "$1: service_role cannot execute a draft RPC"
  [ "$(q "select count(*) from (values ('order_documents'),('order_logistics'),('order_logistics_events')) t(n) where has_table_privilege('anon','public.'||n,'SELECT,INSERT,UPDATE,DELETE') or has_table_privilege('authenticated','public.'||n,'INSERT') or has_table_privilege('authenticated','public.'||n,'UPDATE') or has_table_privilege('authenticated','public.'||n,'DELETE')")" = 0 ] || bad "$1: a browser role has write (or anon any) access to the order tables"
  ok "$1: application roles stay restricted (anon none, authenticated read-only on the tables, no browser EXECUTE on the RPCs, service_role only)"
}
bad() { echo "FAIL $1"; exit 1; }

echo "== 0. mirror production ownership and ACLs (disposable database only)"
sa -q <<'SQL'
ALTER TABLE public.order_documents OWNER TO supabase_admin;
ALTER TABLE public.order_logistics OWNER TO supabase_admin;
ALTER TABLE public.order_logistics_events OWNER TO supabase_admin;
GRANT ALL ON public.order_documents, public.order_logistics, public.order_logistics_events TO postgres, service_role;
GRANT SELECT ON public.order_documents, public.order_logistics, public.order_logistics_events TO authenticated;
SQL
[ "$(q "select count(*) from pg_tables where schemaname='public' and tablename in ('order_documents','order_logistics','order_logistics_events') and tableowner='supabase_admin'")" = 3 ] && ok "tables are owned by supabase_admin" || bad "ownership not mirrored"
PG_SUPER="$(q "select rolsuper::text from pg_roles where rolname='postgres'")"
[ "$PG_SUPER" = false ] && ok "postgres is NOT a superuser here, as in production" || echo "NOTE postgres is a superuser in this runner: the negative controls (steps 2 and 5) are SKIPPED and reported as such, not as PASS"

echo "== 1. state before: the drafts schema is absent (left so by verify-rollback.sh); if present, remove it as the owner first"
if [ "$(q "select count(*) from pg_proc where proname='save_order_voucher_draft'")" != 0 ]; then sa -q < "$RB" >/dev/null; fi
[ "$(q "select count(*) from pg_proc where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition')")" = 0 ] && ok "no draft functions" || bad "draft functions present"

echo "== 2. negative control: postgres (not the owner) cannot run the migration"
if [ "$PG_SUPER" = false ]; then
  if out="$(pg -1 -f "$MIG" 2>&1)"; then bad "postgres ran the migration: ownership is not mirrored"; fi
  echo "$out" | grep -qi "must be owner" && ok "postgres is refused: must be owner (as in production)" || { echo "$out" | tail -3; bad "unexpected error from postgres"; }
  [ "$(q "select count(*) from pg_proc where proname='save_order_voucher_draft'")" = 0 ] && ok "failed attempt left no partial change" || bad "partial change after refused migration"
else echo "SKIP negative control (postgres is a superuser in this runner)"; fi

echo "== 3. the procedure: migration as the table owner, one transaction"
sa -1 -q < "$MIG" >/dev/null
[ "$(q "select count(*) from pg_proc where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition')")" = 4 ] && ok "4 draft functions created" || bad "functions missing after migration"
[ "$(q "select count(*) from pg_proc where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition','order_documents_guard') and pg_get_userbyid(proowner)<>'postgres'")" = 0 ] && ok "functions are owned by postgres like the existing ones" || bad "function owner differs"
app_roles_restricted "after migration as supabase_admin"

echo "== 3b. isolate the behaviour test: verify-rollback.sh ran ROLLBACK.sql (which ends in COMMIT) inside the fixture transaction, so its synthetic rows are committed in this DISPOSABLE database"
# The fixtures use fixed emails and global request_keys; stale copies would collide (users_email_partial_key). Remove them as the owner; db-url.sh already refused non-loopback.
# Triggers are bypassed only for this cleanup (session_replication_role=replica, also disables the BEFORE TRUNCATE guards); every row below is synthetic.
sa -q <<'SQL' >/dev/null
SET session_replication_role = replica;
TRUNCATE TABLE auth.users CASCADE;
SQL
[ "$(q "select count(*) from auth.users where email like 'olg-%@example.invalid'")" = 0 ] && [ "$(q "select count(*) from public.order_documents where request_key in ('dr-1','seed-1')")" = 0 ] \
  && ok "stale synthetic fixtures removed (disposable database)" || bad "stale synthetic fixtures still present"

echo "== 4. behaviour test with production-like ownership (SECURITY DEFINER owned by postgres acting on supabase_admin-owned tables)"
bash scripts/qa/voucher-drafts/run-sql.sh >/tmp/voucher-owner-behaviour.log 2>&1 || { tail -15 /tmp/voucher-owner-behaviour.log; bad "behaviour test failed under production-like ownership"; }
[ "$(grep -c 'NOTICE:  PASS' /tmp/voucher-owner-behaviour.log)" -ge 30 ] && ok "behaviour test: $(grep -c 'NOTICE:  PASS' /tmp/voucher-owner-behaviour.log) assertions PASS" || bad "behaviour test incomplete"

echo "== 5. negative control: postgres cannot run the rollback either; nothing changes"
if [ "$PG_SUPER" = false ]; then
  if out="$(pg -f "$RB" 2>&1)"; then bad "postgres ran the rollback"; fi
  echo "$out" | grep -qiE "must be owner|permission denied" && ok "postgres is refused for ROLLBACK.sql" || { echo "$out" | tail -3; bad "unexpected rollback error"; }
  [ "$(q "select count(*) from pg_proc where proname='save_order_voucher_draft'")" = 1 ] && ok "refused rollback left the schema intact (transaction aborted)" || bad "refused rollback changed state"
else echo "SKIP negative control (postgres is a superuser in this runner)"; fi

echo "== 6. the rollback as the table owner"
sa -q < "$RB" >/dev/null
[ "$(q "select count(*) from pg_proc where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition')")" = 0 ] && ok "draft functions removed" || bad "functions remain after rollback"
[ "$(q "select count(*) from pg_constraint where conname='order_documents_status_check' and pg_get_constraintdef(oid) like '%draft%'")" = 0 ] && ok "status CHECK restored" || bad "CHECK still allows draft"
[ "$(q "select count(*) from pg_trigger where tgrelid in ('public.order_documents'::regclass,'public.order_logistics_events'::regclass) and not tgisinternal and tgenabled<>'O'")" = 0 ] && ok "triggers re-enabled" || bad "a trigger stayed disabled"
echo "== 7. the same procedure WITHOUT superuser: a NOSUPERUSER role that only owns the tables (and is a member of postgres, as needed for OWNER TO postgres)"
echo "INFO supabase_admin rolsuper=$(q "select rolsuper from pg_roles where rolname='supabase_admin'") here (it is a superuser in production too); the probe below shows the procedure needs table OWNERSHIP, not superuser rights"
sa -q <<'SQL'
DROP ROLE IF EXISTS vd_owner_probe;
CREATE ROLE vd_owner_probe NOSUPERUSER NOCREATEROLE NOCREATEDB NOLOGIN NOBYPASSRLS;
GRANT postgres TO vd_owner_probe;
GRANT USAGE, CREATE ON SCHEMA public TO vd_owner_probe;
ALTER TABLE public.order_documents OWNER TO vd_owner_probe;
ALTER TABLE public.order_logistics OWNER TO vd_owner_probe;
ALTER TABLE public.order_logistics_events OWNER TO vd_owner_probe;
GRANT ALL ON public.order_documents, public.order_logistics, public.order_logistics_events TO postgres, service_role;
GRANT SELECT ON public.order_documents, public.order_logistics, public.order_logistics_events TO authenticated;
SQL
[ "$(q "select (not rolsuper)::text from pg_roles where rolname='vd_owner_probe'")" = true ] && ok "probe role is NOT a superuser" || bad "probe role is a superuser"
own() { { echo "SET ROLE vd_owner_probe;"; cat "$1"; } | sa "${@:2}"; }   # the session runs with the probe role's (non-superuser) privileges
[ "$(printf "SET ROLE vd_owner_probe;\nselect (select rolsuper from pg_roles where rolname=current_user)::text;" | sa -qAt | tail -1)" = false ] && ok "session runs as a non-superuser" || bad "session is still a superuser"
own "$MIG" -1 -q >/dev/null
[ "$(q "select count(*) from pg_proc where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition')")" = 4 ] && ok "migration succeeded as a non-superuser table owner" || bad "migration failed without superuser"
app_roles_restricted "after migration as non-superuser owner"
own "$RB" -q >/dev/null
[ "$(q "select count(*) from pg_proc where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition')")" = 0 ] && ok "rollback succeeded as a non-superuser table owner" || bad "rollback failed without superuser"
[ "$(q "select count(*) from pg_trigger where tgrelid in ('public.order_documents'::regclass,'public.order_logistics_events'::regclass) and not tgisinternal and tgenabled<>'O'")" = 0 ] && ok "triggers re-enabled after the non-superuser rollback" || bad "a trigger stayed disabled"
# leave the disposable database tidy: tables back to supabase_admin, probe role removed
sa -q <<'SQL'
ALTER TABLE public.order_documents OWNER TO supabase_admin;
ALTER TABLE public.order_logistics OWNER TO supabase_admin;
ALTER TABLE public.order_logistics_events OWNER TO supabase_admin;
REVOKE ALL ON SCHEMA public FROM vd_owner_probe;
DROP OWNED BY vd_owner_probe;
DROP ROLE vd_owner_probe;
SQL
echo "OWNER_PROCEDURE=PASS"
