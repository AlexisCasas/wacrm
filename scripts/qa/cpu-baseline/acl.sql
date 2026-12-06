-- Catalog only: owner and full grant list of every application function and relation, `category | key | owner | grants`.
set search_path = "$user", public, extensions;
select concat_ws(E'\t', cat, k, owner, acl) from (
  select 'function' cat, p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' k, pg_get_userbyid(p.proowner)::text owner,
         (select string_agg(x::text, ' ' order by x::text collate "C") from unnest(coalesce(p.proacl, acldefault('f', p.proowner))) x) acl
  from pg_proc p where p.pronamespace = 'public'::regnamespace
    and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
  union all
  select 'relation', c.relname::text, pg_get_userbyid(c.relowner)::text,
         (select string_agg(x::text, ' ' order by x::text collate "C") from unnest(coalesce(c.relacl, acldefault('r', c.relowner))) x)
  from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r','p','v','m','S')
    and not exists (select 1 from pg_depend d where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
) x order by cat, k collate "C";
