-- Definition of every object that existed BEFORE Phase 3 (names captured in public_before), one line each.
\pset tuples_only on
\pset format unaligned
SELECT 'function ' || p.oid::regprocedure || ' ' || md5(pg_get_functiondef(p.oid)) || ' ' || coalesce(p.proacl::text, '')
  FROM pg_proc p JOIN f3_before.objects b ON b.kind = 'function' AND b.name = p.oid::regprocedure::text
UNION ALL
SELECT 'trigger ' || c.relname || ' ' || t.tgname || ' ' || md5(pg_get_triggerdef(t.oid)) || ' ' || t.tgenabled::text
  FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN f3_before.objects b ON b.kind = 'table' AND b.name = c.oid::regclass::text WHERE NOT t.tgisinternal
UNION ALL
SELECT 'constraint ' || c.relname || ' ' || k.conname || ' ' || pg_get_constraintdef(k.oid)
  FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid JOIN f3_before.objects b ON b.kind = 'table' AND b.name = c.oid::regclass::text
UNION ALL
SELECT 'column ' || c.relname || ' ' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull
  FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN f3_before.objects b ON b.kind = 'table' AND b.name = c.oid::regclass::text WHERE a.attnum > 0 AND NOT a.attisdropped
UNION ALL
SELECT 'index ' || i.indexrelid::regclass || ' ' || pg_get_indexdef(i.indexrelid)
  FROM pg_index i JOIN f3_before.objects b ON b.kind = 'table' AND b.name = i.indrelid::regclass::text
UNION ALL
SELECT 'policy ' || pol.tablename || ' ' || pol.policyname || ' ' || coalesce(pol.qual, '') || ' ' || coalesce(pol.with_check, '')
  FROM pg_policies pol JOIN f3_before.objects b ON b.kind = 'table' AND b.name = (pol.schemaname || '.' || pol.tablename)::regclass::text
UNION ALL
SELECT 'acl ' || c.relname || ' ' || coalesce(c.relacl::text, '') || ' rls=' || c.relrowsecurity
  FROM pg_class c JOIN f3_before.objects b ON b.kind = 'table' AND b.name = c.oid::regclass::text
ORDER BY 1;
