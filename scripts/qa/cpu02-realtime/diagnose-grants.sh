#!/usr/bin/env bash
# DISPOSABLE GITHUB ACTIONS ONLY. Read-only diagnosis of the service client and the grants on the local stack.
# Prints booleans, role names and error codes. Never prints keys, JWTs or headers.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = "true" ] || { echo 'refusing to run outside GitHub Actions'; exit 2; }
[ "${LOCAL_URL:-}" = "http://127.0.0.1:54321" ] || { echo 'refusing: not the loopback stack'; exit 2; }
psql_() { docker exec -i supabase_db_wacrm psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 -At -F ' | ' "$@"; }

echo '== client keys (claim only) =='
node -e '
const claim = (k) => { try { const p = JSON.parse(Buffer.from(k.split(".")[1], "base64url").toString()); return { role: p.role, expired: p.exp ? p.exp * 1000 < Date.now() : false }; } catch { return { role: "unparseable" }; } };
for (const [n, k] of [["LOCAL_SERVICE", process.env.LOCAL_SERVICE], ["LOCAL_ANON", process.env.LOCAL_ANON]]) console.log(n, JSON.stringify(claim(k || "")), "same_as_other=" + (process.env.LOCAL_SERVICE === process.env.LOCAL_ANON));
'

echo '== PostgREST with the service key =='
for t in profiles accounts conversations; do
  code=$(curl -s -o "$RUNNER_TEMP/pgrst.$t" -w '%{http_code}' -H "apikey: $LOCAL_SERVICE" -H "Authorization: Bearer $LOCAL_SERVICE" "$LOCAL_URL/rest/v1/$t?select=*&limit=0")
  echo "$t http=$code body=$(head -c 200 "$RUNNER_TEMP/pgrst.$t" | sed -E 's/eyJ[A-Za-z0-9_.-]{20,}/[REDACTED]/g')"
done

echo '== has_table_privilege (SELECT/INSERT/UPDATE) =='
psql_ -c "select r.rolname, c.relname, has_table_privilege(r.rolname, c.oid, 'select') s, has_table_privilege(r.rolname, c.oid, 'insert') i, has_table_privilege(r.rolname, c.oid, 'update') u
          from pg_roles r cross join pg_class c join pg_namespace n on n.oid = c.relnamespace
          where n.nspname = 'public' and c.relname in ('profiles','accounts','conversations','messages','contacts','conversation_routing','order_integration_settings') and r.rolname in ('anon','authenticated','service_role')
          order by 2, 1"
echo '== schema usage =='
psql_ -c "select r.rolname, has_schema_privilege(r.rolname, 'public', 'usage') from pg_roles r where r.rolname in ('anon','authenticated','service_role') order by 1"
echo '== default privileges for new public tables =='
psql_ -c "select pg_get_userbyid(defaclrole), defaclobjtype, defaclacl::text from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace where n.nspname = 'public' order by 1, 2"
echo '== tables in public without a grant to service_role =='
psql_ -c "select count(*) filter (where not has_table_privilege('service_role', c.oid, 'select')) as no_select, count(*) as total from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relkind = 'r'"
echo '== config used by this stack =='
grep -nE 'auto_expose_new_tables' supabase/config.toml || echo 'auto_expose_new_tables not set in supabase/config.toml'
echo '== profile bootstrap trigger =='
psql_ -c "select tgname, tgenabled from pg_trigger where tgrelid = 'auth.users'::regclass and not tgisinternal order by 1"
echo '== sign-up bootstrap (service role through GoTrue, then SQL count) =='
node -e '
const { createRequire } = require("node:module"); const req = createRequire(require("node:path").join(process.cwd(), "package.json"));
const { createClient } = req("@supabase/supabase-js");
const a = createClient(process.env.LOCAL_URL, process.env.LOCAL_SERVICE, { auth: { persistSession: false } });
(async () => {
  const email = "diag" + Math.random().toString(16).slice(2, 8) + "@example.invalid";
  const { data, error } = await a.auth.admin.createUser({ email, password: require("node:crypto").randomBytes(18).toString("base64url"), email_confirm: true });
  if (error) { console.log("createUser error:", error.message); return; }
  console.log("DIAG_USER=" + data.user.id);
})();' | tee "$RUNNER_TEMP/diag-user.txt"
uid=$(sed -n 's/^DIAG_USER=//p' "$RUNNER_TEMP/diag-user.txt")
if [ -n "$uid" ]; then
  psql_ -c "select 'profile_rows=' || count(*) from public.profiles where user_id = '$uid'"
  psql_ -c "select 'account_rows=' || count(*) from public.accounts where owner_user_id = '$uid'"
  psql_ -c "delete from public.profiles where user_id = '$uid'; delete from public.accounts where owner_user_id = '$uid'; delete from auth.users where id = '$uid'" > /dev/null || echo 'diag user cleanup failed (disposable stack)'
fi
