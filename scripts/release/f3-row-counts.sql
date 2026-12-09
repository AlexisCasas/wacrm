-- One line per application table: schema.table rows. Compared between a source and its restored copy.
SELECT format('%s.%s %s', schemaname, tablename,
       (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', schemaname, tablename), FALSE, TRUE, '')))[1]::text)
  FROM pg_tables WHERE schemaname IN ('public', 'auth', 'storage') ORDER BY 1;
