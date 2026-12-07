#!/usr/bin/env bash
# Prints a deterministic fingerprint of the CPU-01/CPU-02 objects of the DISPOSABLE local database (docker container supabase_db_wacrm only).
set -euo pipefail
exec docker exec -i supabase_db_wacrm psql -X -At -U postgres -d postgres -v ON_ERROR_STOP=1 <<'SQL'
select 'rpc_attrs|'||concat_ws('|',l.lanname,p.prosecdef,p.provolatile,pg_get_function_arguments(p.oid),pg_get_function_result(p.oid),coalesce(array_to_string(p.proconfig,','),''),pg_get_userbyid(p.proowner),coalesce(p.proacl::text,''))
  from pg_proc p join pg_language l on l.oid=p.prolang where p.oid='public.inbox_conversation_order_states(uuid,uuid[])'::regprocedure;
select 'rpc_md5|'||md5(btrim(regexp_replace(prosrc,'\s+',' ','g'))) from pg_proc where oid='public.inbox_conversation_order_states(uuid,uuid[])'::regprocedure;
select 'helper|'||p.proname||'|'||p.prosecdef||'|'||pg_get_userbyid(p.proowner)||'|'||coalesce(p.proacl::text,'')||'|'||coalesce(array_to_string(p.proconfig,','),'')||'|'||md5(btrim(regexp_replace(p.prosrc,'\s+',' ','g')))
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='wacrm_rls_ctx' order by p.proname;
select 'schema_acl|'||coalesce(nspacl::text,'') from pg_namespace where nspname='wacrm_rls_ctx';
select 'policy|'||polname||'|'||polcmd::text||'|'||polroles::text||'|'||coalesce(pg_get_expr(polqual,polrelid),'')||'|'||coalesce(pg_get_expr(polwithcheck,polrelid),'')
  from pg_policy where polrelid='public.conversations'::regclass order by polname;
SQL
