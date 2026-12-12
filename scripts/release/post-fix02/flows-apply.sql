-- Sets config.mark_payment_pending_24h = true on EXACTLY the 5 audited nodes. Idempotent (already-applied nodes are skipped). Nothing else is touched.
BEGIN;
SET LOCAL lock_timeout = '3s'; SET LOCAL statement_timeout = '15s';
\i flows-preflight.sql
CREATE TEMP TABLE _before AS SELECT n.id, n.node_key, md5(n.config::text) AS md5_before
  FROM flow_nodes n JOIN _nodes t ON n.flow_id = t.flow_id AND n.node_key = t.node_key;
WITH upd AS (
  UPDATE flow_nodes n SET config = n.config || '{"mark_payment_pending_24h": true}'::jsonb
  FROM _nodes t WHERE n.flow_id = t.flow_id AND n.node_key = t.node_key
    AND md5(n.config::text) = t.expected_md5 AND n.config->>'mark_payment_pending_24h' IS NULL
  RETURNING n.node_key)
SELECT count(*) AS updated_now FROM upd;
SELECT b.node_key, b.md5_before, md5(n.config::text) AS md5_after, n.config->>'mark_payment_pending_24h' AS flag
  FROM _before b JOIN flow_nodes n ON n.id = b.id ORDER BY 1;
DO $$ BEGIN
  IF (SELECT count(*) FROM flow_nodes n JOIN _nodes t ON n.flow_id = t.flow_id AND n.node_key = t.node_key WHERE n.config->>'mark_payment_pending_24h' = 'true') <> 5 THEN
    RAISE EXCEPTION 'KIT_APPLY_FAILED: not exactly 5 nodes carry the flag'; END IF;
  IF (SELECT count(*) FROM flow_nodes WHERE config ? 'mark_payment_pending_24h') <> 5 THEN
    RAISE EXCEPTION 'KIT_APPLY_FAILED: another node carries the flag'; END IF;
END $$;
COMMIT;
