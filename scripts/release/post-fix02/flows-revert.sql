-- Removes the flag from the same 5 nodes only and checks that every md5 is back to the audited value.
BEGIN;
SET LOCAL lock_timeout = '3s'; SET LOCAL statement_timeout = '15s';
\i flows-preflight.sql
UPDATE flow_nodes n SET config = n.config - 'mark_payment_pending_24h'
  FROM _nodes t WHERE n.flow_id = t.flow_id AND n.node_key = t.node_key AND n.config ? 'mark_payment_pending_24h';
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM flow_nodes n JOIN _nodes t ON n.flow_id = t.flow_id AND n.node_key = t.node_key WHERE md5(n.config::text) <> t.expected_md5) THEN
    RAISE EXCEPTION 'KIT_REVERT_FAILED: a node did not return to its audited md5'; END IF;
END $$;
COMMIT;
