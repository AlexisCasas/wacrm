-- READ-ONLY. Exactly 5 nodes; each must match the audited state (flow id, node_key, type, md5) either BEFORE (flag absent) or AFTER (flag true, rest identical).
CREATE TEMP TABLE _nodes(flow_id uuid, node_key text, expected_md5 text, note text, account_like text);
INSERT INTO _nodes VALUES
 ('0ccac5ae-8f7b-4ebb-9f60-e77f296533c9','send_message_12','b8426cf2e22fcb79c6dcf99e4d23f83e','Adelanto S/ 20','4d04a2e0%'),
 ('0ccac5ae-8f7b-4ebb-9f60-e77f296533c9','send_message_8','27614592735bcd602a0e16190b3dd91d','Adelanto S/ 30','4d04a2e0%'),
 ('0ccac5ae-8f7b-4ebb-9f60-e77f296533c9','send_message_5','0b9fa653cfd1b9c60221b40f875ee1b8','Adelanto S/ 40','4d04a2e0%'),
 ('0ccac5ae-8f7b-4ebb-9f60-e77f296533c9','send_message_2','115b950026898a826dbb4033227c16c0','Adelanto S/ 50','4d04a2e0%'),
 ('e3e047fd-3210-439f-9a62-8fbbdcd3c798','send_message','8aea91a1d7b0464524ae7630354aa5fa','PAGO O YAPE texto final','c35b393f%');
DO $$
DECLARE r record; bad text := '';
BEGIN
  FOR r IN SELECT t.*, n.id AS node_id, n.node_type, n.config, f.status AS flow_status, f.account_id::text AS flow_account
           FROM _nodes t LEFT JOIN flow_nodes n ON n.flow_id = t.flow_id AND n.node_key = t.node_key
           LEFT JOIN flows f ON f.id = t.flow_id LOOP
    IF r.node_id IS NULL THEN bad := bad || format(' [%s/%s missing]', r.flow_id, r.node_key);
    ELSIF r.flow_account NOT LIKE r.account_like THEN bad := bad || format(' [%s flow belongs to another account]', r.node_key);
    ELSIF r.node_type <> 'send_message' THEN bad := bad || format(' [%s type %s]', r.node_key, r.node_type);
    ELSIF r.flow_status <> 'active' THEN bad := bad || format(' [%s flow %s]', r.node_key, r.flow_status);
    ELSIF NOT (md5(r.config::text) = r.expected_md5
            OR (r.config->>'mark_payment_pending_24h' = 'true' AND md5((r.config - 'mark_payment_pending_24h')::text) = r.expected_md5)) THEN
      bad := bad || format(' [%s md5 differs from the audit]', r.node_key);
    END IF;
  END LOOP;
  IF bad <> '' THEN RAISE EXCEPTION 'KIT_PREFLIGHT_FAILED:%', bad; END IF;
  RAISE NOTICE 'flows preflight OK (5 nodes match the audit)';
END $$;
