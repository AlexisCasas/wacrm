-- One line per public-schema object: definition, owner, grants. Two equal outputs = same schema.
SELECT regexp_replace(line, '\s+', ' ', 'g') FROM (
  SELECT 'F|'||p.oid::regprocedure||'|'||pg_get_userbyid(proowner)||'|'||coalesce(proacl::text,'')||'|'||md5(pg_get_functiondef(p.oid)) AS line
    FROM pg_proc p WHERE pronamespace='public'::regnamespace AND prokind IN ('f','p')
  UNION ALL SELECT 'R|'||relname||'|'||relkind::text||'|'||pg_get_userbyid(relowner)||'|'||coalesce(relacl::text,'')||'|'||relrowsecurity
    FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','v','m','S')
  UNION ALL SELECT 'C|'||c.relname||'.'||a.attname||'|'||format_type(a.atttypid,a.atttypmod)||'|'||a.attnotnull||'|'||coalesce(pg_get_expr(d.adbin,d.adrelid),'')||'|'||coalesce(a.attacl::text,'')
    FROM pg_attribute a JOIN pg_class c ON c.oid=a.attrelid LEFT JOIN pg_attrdef d ON d.adrelid=a.attrelid AND d.adnum=a.attnum
   WHERE c.relnamespace='public'::regnamespace AND c.relkind IN ('r','v','m') AND a.attnum>0 AND NOT a.attisdropped
  UNION ALL SELECT 'K|'||conrelid::regclass||'|'||conname||'|'||pg_get_constraintdef(oid) FROM pg_constraint WHERE connamespace='public'::regnamespace
  UNION ALL SELECT 'I|'||indexdef FROM pg_indexes WHERE schemaname='public'
  UNION ALL SELECT 'T|'||pg_get_triggerdef(t.oid)||'|'||t.tgenabled::text FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
   WHERE c.relnamespace='public'::regnamespace AND NOT t.tgisinternal
  UNION ALL SELECT 'P|'||tablename||'|'||policyname||'|'||cmd||'|'||roles::text||'|'||coalesce(qual,'')||'|'||coalesce(with_check,'') FROM pg_policies WHERE schemaname='public'
) s, LATERAL (SELECT 1) x ORDER BY 1;
