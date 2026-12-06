-- Schema fingerprint of the application schema: one row per object, `category | key | md5(definition)`. Catalog only: it never reads
-- application rows. The same file runs on the disposable CI database and (read-only) against the reference catalog; only the per-category
-- digests of the reference are versioned (parity/reference-digests.tsv).
-- pg_get_constraintdef() and pg_policies deparse names according to search_path, and the CI role (supabase_admin) has `auth` in its
-- own default while the reference was read as `postgres`. Pin the reference value so both sides spell `auth.` objects the same way.
set search_path = "$user", public, extensions;
with
app_proc as (
  select p.* from pg_proc p
  where p.pronamespace = 'public'::regnamespace
    and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
),
app_rel as (
  select c.* from pg_class c
  where c.relnamespace = 'public'::regnamespace and c.relkind in ('r','p','v','m')
    and not exists (select 1 from pg_depend d where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
),
sig as (select p.oid, p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' k from app_proc p),
roles(r) as (values ('anon'), ('authenticated'), ('service_role')),
items(cat, k, v) as (
  select 'function', s.k,
         concat_ws('|', btrim(regexp_replace(p.prosrc, '\s+', ' ', 'g')), l.lanname, p.prosecdef::text, p.provolatile::text, p.proisstrict::text,
                   pg_get_function_result(p.oid), coalesce(array_to_string(p.proconfig, ','), ''))
  from app_proc p join sig s on s.oid = p.oid join pg_language l on l.oid = p.prolang
  union all
  select 'function_owner', s.k, pg_get_userbyid(p.proowner) from app_proc p join sig s on s.oid = p.oid
  union all
  select 'function_privilege', s.k || ' ' || r, has_function_privilege(r, s.oid, 'EXECUTE')::text from sig s cross join roles
  union all
  select 'relation', c.relname, concat_ws('|', c.relkind::text, c.relrowsecurity::text, c.relforcerowsecurity::text,
         case when c.relkind in ('v','m') then btrim(regexp_replace(pg_get_viewdef(c.oid), '\s+', ' ', 'g')) end,
         coalesce(array_to_string(c.reloptions, ','), ''))
  from app_rel c
  union all
  select 'relation_owner', c.relname, pg_get_userbyid(c.relowner) from app_rel c
  union all
  select 'relation_privilege', c.relname || ' ' || r,
         concat_ws(',', has_table_privilege(r, c.oid, 'SELECT')::text, has_table_privilege(r, c.oid, 'INSERT')::text,
                   has_table_privilege(r, c.oid, 'UPDATE')::text, has_table_privilege(r, c.oid, 'DELETE')::text)
  from app_rel c cross join roles
  union all
  select 'column', c.relname || '.' || a.attname,
         concat_ws('|', format_type(a.atttypid, a.atttypmod), a.attnotnull::text, a.attidentity::text, a.attgenerated::text,
                   coalesce(pg_get_expr(d.adbin, d.adrelid), ''))
  from app_rel c join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
  left join pg_attrdef d on d.adrelid = c.oid and d.adnum = a.attnum
  union all
  select 'policy', tablename || '.' || policyname,
         concat_ws('|', cmd, permissive, (select string_agg(x::text, ',' order by x::text) from unnest(roles) x),
                   btrim(regexp_replace(coalesce(qual, ''), '\s+', ' ', 'g')), btrim(regexp_replace(coalesce(with_check, ''), '\s+', ' ', 'g')))
  from pg_policies where schemaname = 'public'
  union all
  select 'index', c.relname || '.' || ic.relname, concat_ws('|', pg_get_indexdef(i.indexrelid), i.indisvalid::text)
  from pg_index i join app_rel c on c.oid = i.indrelid join pg_class ic on ic.oid = i.indexrelid
  union all
  select 'constraint', c.relname || '.' || o.conname, concat_ws('|', pg_get_constraintdef(o.oid), o.convalidated::text)
  from pg_constraint o join app_rel c on c.oid = o.conrelid
  union all
  select 'trigger', n.nspname || '.' || c.relname || '.' || t.tgname, concat_ws('|', pg_get_triggerdef(t.oid), t.tgenabled::text)
  from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
  join pg_proc p on p.oid = t.tgfoid
  where not t.tgisinternal and p.pronamespace = 'public'::regnamespace
  union all
  select 'enum', t.typname, string_agg(e.enumlabel, ',' order by e.enumsortorder)
  from pg_type t join pg_enum e on e.enumtypid = t.oid where t.typnamespace = 'public'::regnamespace group by t.typname
  union all
  select 'publication', tablename, 'member' from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public'
  union all
  select 'extension', extname, 'installed' from pg_extension
  union all
  select 'extension_version', extname, extversion from pg_extension
  union all
  select 'role_setting', rolname, coalesce((select string_agg(x, ';' order by x) from unnest(rolconfig) x where x not like 'session_preload_libraries=%'), '')
  from pg_roles where rolname in ('anon', 'authenticated', 'authenticator')
  union all
  select 'app_role', rolname, concat_ws(',', rolcanlogin::text, rolinherit::text, rolsuper::text, rolbypassrls::text, rolcreaterole::text, rolcreatedb::text)
  from pg_roles where rolname like 'wacrm\_%'
)
select cat || E'\t' || k || E'\t' || md5(v) from items order by 1;
