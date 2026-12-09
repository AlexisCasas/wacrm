-- ============================================================
-- 20270112000000_non_pickup_units_per_line
--
-- Fase 3 · F3-04B / F3-04C: a returned parcel with several products (or several pieces of one) is inspected, held and proposed PIECE BY
-- PIECE. Until now one parcel was one unit, so a single damaged piece blocked the rest and one hold took everything.
-- The lines are the order's own items; an order without items is one line from its header. The price kept as "original" is the piece's.
-- Everything else stands: exclusive hold per unit, the same blockers, and NO sale (trigger of 20270104000000).
-- Additive for production: changes only Phase 3 objects, none applied anywhere.
-- ============================================================

ALTER TABLE public.non_pickup_recovered_units
  ADD COLUMN line_number INTEGER NOT NULL DEFAULT 1 CHECK (line_number BETWEEN 1 AND 20),
  ADD COLUMN item_index INTEGER NOT NULL DEFAULT 1 CHECK (item_index BETWEEN 1 AND 10000),
  ADD COLUMN product_name TEXT,
  ADD COLUMN unit_price NUMERIC(12,2);
UPDATE public.non_pickup_recovered_units u SET product_name = o.product, unit_price = round(o.price / GREATEST(o.quantity, 1), 2)
  FROM public.order_confirmations o WHERE o.id = u.order_id AND o.account_id = u.account_id;
ALTER TABLE public.non_pickup_recovered_units
  ALTER COLUMN product_name SET NOT NULL,
  ALTER COLUMN unit_price SET NOT NULL,
  DROP CONSTRAINT non_pickup_recovered_units_account_id_case_id_key,
  ADD CONSTRAINT non_pickup_recovered_units_piece_key UNIQUE (account_id, case_id, line_number, item_index);

CREATE FUNCTION public.non_pickup_order_lines(p_account UUID, p_order UUID)
RETURNS TABLE (line_number INTEGER, product_name TEXT, quantity INTEGER, unit_price NUMERIC)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT i.line_number::integer, i.product_name, i.quantity, i.unit_price
    FROM public.order_confirmation_items i WHERE i.account_id = p_account AND i.order_id = p_order
  UNION ALL
  SELECT 1, o.product, GREATEST(o.quantity, 1), round(o.price / GREATEST(o.quantity, 1), 2)
    FROM public.order_confirmations o
   WHERE o.account_id = p_account AND o.id = p_order
     AND NOT EXISTS (SELECT 1 FROM public.order_confirmation_items i WHERE i.account_id = p_account AND i.order_id = p_order)
$$;
ALTER FUNCTION public.non_pickup_order_lines(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_order_lines(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

DROP FUNCTION public.verify_non_pickup_unit(UUID, UUID, UUID, TEXT, INTEGER, BOOLEAN, TEXT, TEXT);
CREATE FUNCTION public.verify_non_pickup_unit(
  p_account UUID, p_actor UUID, p_case UUID, p_request_key TEXT, p_expected_version INTEGER, p_product_matches BOOLEAN,
  p_condition TEXT, p_reason TEXT, p_line INTEGER DEFAULT NULL, p_item INTEGER DEFAULT NULL
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  a RECORD;
  c public.non_pickup_cases%ROWTYPE;
  u public.non_pickup_recovered_units%ROWTYPE;
  v_receipt UUID;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_hash TEXT;
  v_status TEXT;
  v_replay JSONB;
  v_version INTEGER;
  v_line RECORD;
  v_line_number INTEGER := p_line;
  v_item INTEGER := p_item;
BEGIN
  SELECT * INTO a FROM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_case IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$' OR p_expected_version IS NULL OR p_expected_version < 0
     OR p_product_matches IS NULL OR p_condition IS NULL OR p_condition NOT IN ('intact', 'damaged', 'incomplete')
     OR v_reason IS NULL OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF a.actor_area <> 'logistics' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'logistics_verifier_required'); END IF;
  v_hash := md5(jsonb_build_array('verify', p_actor, p_case, p_expected_version, p_product_matches, p_condition, v_reason, p_line, p_item)::text);
  v_replay := public.non_pickup_unit_replay(p_account, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  SELECT * INTO c FROM public.non_pickup_cases WHERE account_id = p_account AND id = p_case FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT r.id INTO v_receipt FROM public.non_pickup_return_receipts r
   WHERE r.account_id = p_account AND r.case_id = p_case ORDER BY r.created_at DESC, r.id DESC LIMIT 1;
  IF v_receipt IS NULL OR c.management_status NOT IN ('returned', 'resolved') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'return_not_confirmed');
  END IF;
  -- which physical unit: it may be left out only when the order has exactly one
  IF v_line_number IS NULL AND v_item IS NULL THEN
    IF (SELECT sum(l.quantity) FROM public.non_pickup_order_lines(p_account, c.order_id) l) <> 1 THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'unit_required');
    END IF;
    SELECT l.line_number, 1 INTO v_line_number, v_item FROM public.non_pickup_order_lines(p_account, c.order_id) l;
  END IF;
  SELECT * INTO v_line FROM public.non_pickup_order_lines(p_account, c.order_id) l WHERE l.line_number = v_line_number;
  IF NOT FOUND OR v_item IS NULL OR v_item < 1 OR v_item > v_line.quantity THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_unit');
  END IF;
  SELECT * INTO u FROM public.non_pickup_recovered_units
   WHERE account_id = p_account AND case_id = p_case AND line_number = v_line_number AND item_index = v_item FOR UPDATE;
  v_version := COALESCE(u.row_version, 0);
  IF v_version <> p_expected_version THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', v_version); END IF;
  IF u.status = 'reserved' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'unit_reserved', 'row_version', v_version); END IF;

  v_status := CASE WHEN p_product_matches AND p_condition = 'intact' THEN 'available' ELSE 'not_available' END;
  IF v_version = 0 THEN
    INSERT INTO public.non_pickup_recovered_units
      (account_id, case_id, order_id, receipt_id, status, product_matches, unit_condition, line_number, item_index, product_name, unit_price)
      VALUES (p_account, p_case, c.order_id, v_receipt, v_status, p_product_matches, p_condition, v_line_number, v_item, v_line.product_name, v_line.unit_price)
      RETURNING * INTO u;
  ELSE
    UPDATE public.non_pickup_recovered_units SET status = v_status, product_matches = p_product_matches, unit_condition = p_condition,
      receipt_id = v_receipt, row_version = v_version + 1, updated_at = clock_timestamp() WHERE id = u.id;
  END IF;
  PERFORM public.non_pickup_unit_log(p_account, u.id, v_version + 1, 'verified', CASE WHEN v_version > 0 THEN u.status END, v_status, v_reason,
    jsonb_build_object('product_matches', p_product_matches, 'condition', p_condition, 'receipt_id', v_receipt, 'line', v_line_number, 'item', v_item),
    p_actor, a.actor_name, a.actor_area, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'unit_id', u.id, 'row_version', v_version + 1, 'status', v_status);
END $$;

CREATE OR REPLACE FUNCTION public.save_non_pickup_resale_proposal(
  p_account UUID, p_actor UUID, p_unit UUID, p_request_key TEXT, p_expected_version INTEGER, p_negotiated_price NUMERIC,
  p_expenses JSONB, p_new_order UUID, p_note TEXT
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  a RECORD;
  u public.non_pickup_recovered_units%ROWTYPE;
  v_hold public.non_pickup_unit_reservations%ROWTYPE;
  v_note TEXT := NULLIF(btrim(p_note), '');
  v_hash TEXT;
  v_replay JSONB;
  v_total NUMERIC(12,2);
  v_price NUMERIC(12,2);
  v_version INTEGER;
  v_blockers TEXT[];
BEGIN
  SELECT * INTO a FROM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_unit IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$' OR p_expected_version IS NULL
     OR p_negotiated_price IS NULL OR p_negotiated_price <= 0 OR p_negotiated_price <> round(p_negotiated_price, 2) OR p_negotiated_price > 99999999
     OR v_note IS NULL OR char_length(v_note) > 500 OR p_expenses IS NULL OR jsonb_typeof(p_expenses) <> 'array' THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_expenses) > 20 OR EXISTS (
       SELECT 1 FROM jsonb_array_elements(p_expenses) e
        WHERE jsonb_typeof(e) <> 'object' OR jsonb_typeof(e -> 'concept') IS DISTINCT FROM 'string'
           OR char_length(btrim(e ->> 'concept')) NOT BETWEEN 1 AND 80 OR jsonb_typeof(e -> 'amount') IS DISTINCT FROM 'number'
           OR (e ->> 'amount')::numeric <= 0 OR (e ->> 'amount')::numeric > 99999999) THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  v_hash := md5(jsonb_build_array('proposal', p_actor, p_unit, p_expected_version, p_negotiated_price::numeric(12,2), p_expenses, p_new_order, v_note)::text);
  v_replay := public.non_pickup_unit_replay(p_account, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  SELECT * INTO u FROM public.non_pickup_recovered_units WHERE account_id = p_account AND id = p_unit;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  -- the tracking lock first (as the hold does): a pickup or a reappearance cannot cross with this proposal
  PERFORM public.order_shipments_lock(u.order_id);
  SELECT * INTO u FROM public.non_pickup_recovered_units WHERE account_id = p_account AND id = p_unit FOR UPDATE;
  IF u.row_version <> p_expected_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', u.row_version);
  END IF;
  SELECT * INTO v_hold FROM public.non_pickup_unit_reservations WHERE account_id = p_account AND unit_id = p_unit AND status = 'held';
  IF u.status <> 'reserved' OR v_hold.id IS NULL OR v_hold.expires_at <= clock_timestamp() THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_reserved', 'row_version', u.row_version);
  END IF;
  -- a hold made yesterday does not allow a proposal if something changed since
  v_blockers := public.non_pickup_unit_blockers(p_account, u.id);
  IF v_blockers && ARRAY['original_pickup', 'original_customer_returned', 'ambiguous_payment', 'case_not_returned'] THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'blocked', 'blockers', to_jsonb(v_blockers), 'row_version', u.row_version);
  END IF;
  IF p_new_order IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_resale_order:' || p_new_order::text, 0));
    IF p_new_order = u.order_id
       OR NOT EXISTS (SELECT 1 FROM public.order_confirmations o WHERE o.account_id = p_account AND o.id = p_new_order)
       OR EXISTS (SELECT 1 FROM public.order_cancellations x WHERE x.account_id = p_account AND x.order_id = p_new_order)
       -- one new order carries one recovered unit: only the latest proposal of each other unit counts
       OR EXISTS (SELECT 1 FROM public.non_pickup_resale_proposals p WHERE p.account_id = p_account AND p.new_order_id = p_new_order AND p.unit_id <> p_unit
                    AND p.version = (SELECT max(q.version) FROM public.non_pickup_resale_proposals q WHERE q.account_id = p_account AND q.unit_id = p.unit_id)) THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_new_order', 'row_version', u.row_version);
    END IF;
  END IF;
  v_price := u.unit_price;
  SELECT COALESCE(sum((e ->> 'amount')::numeric), 0) INTO v_total FROM jsonb_array_elements(p_expenses) e;
  SELECT COALESCE(max(p.version), 0) + 1 INTO v_version FROM public.non_pickup_resale_proposals p WHERE p.account_id = p_account AND p.unit_id = p_unit;

  INSERT INTO public.non_pickup_resale_proposals
    (account_id, unit_id, version, reservation_id, original_order_id, new_order_id, original_price, negotiated_price, expenses, expenses_total,
     note, actor_user_id, actor_name, actor_area)
  VALUES (p_account, p_unit, v_version, v_hold.id, u.order_id, p_new_order, v_price, p_negotiated_price, p_expenses, v_total,
          v_note, p_actor, a.actor_name, a.actor_area);
  UPDATE public.non_pickup_recovered_units SET row_version = row_version + 1, updated_at = clock_timestamp() WHERE id = u.id;
  PERFORM public.non_pickup_unit_log(p_account, u.id, u.row_version + 1, 'proposal', 'reserved', 'reserved', v_note,
    jsonb_build_object('proposal_version', v_version), p_actor, a.actor_name, a.actor_area, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'unit_id', u.id, 'row_version', u.row_version + 1, 'status', 'reserved');
END $$;

-- Every returned parcel, piece by piece: each verified piece, and ONE row per line for the next piece still to inspect (pending_units says
-- how many remain, so a line of thousands stays one row). Pages are of parcels: p_limit parcels plus one.
DROP FUNCTION public.list_non_pickup_units(UUID, UUID, UUID, INTEGER);
CREATE FUNCTION public.list_non_pickup_units(p_account UUID, p_actor UUID, p_after UUID DEFAULT NULL, p_limit INTEGER DEFAULT 25)
RETURNS TABLE (
  case_id UUID, order_id UUID, unit_id UUID, row_version INTEGER, stage TEXT, customer_name TEXT, product TEXT, original_price NUMERIC,
  unit_condition TEXT, product_matches BOOLEAN, held_for TEXT, expires_at TIMESTAMPTZ, proposal JSONB, blockers TEXT[],
  line_number INTEGER, item_index INTEGER, line_quantity INTEGER, line_count INTEGER, pending_units INTEGER
) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
#variable_conflict use_column
BEGIN
  PERFORM public.non_pickup_unit_actor(p_account, p_actor);
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;
  RETURN QUERY
  WITH parcels AS (
    SELECT c.id, c.order_id FROM public.non_pickup_cases c
     WHERE c.account_id = p_account
       AND EXISTS (SELECT 1 FROM public.non_pickup_return_receipts r WHERE r.account_id = p_account AND r.case_id = c.id)
       AND (p_after IS NULL OR c.id < p_after)
     ORDER BY c.id DESC LIMIT p_limit + 1
  ), lines AS (
    SELECT p.id AS case_id, p.order_id, l.line_number, l.product_name, l.quantity, l.unit_price,
           (count(*) OVER (PARTITION BY p.id))::integer AS line_count,
           (SELECT count(*) FROM public.non_pickup_recovered_units u WHERE u.account_id = p_account AND u.case_id = p.id AND u.line_number = l.line_number)::integer AS verified
      FROM parcels p CROSS JOIN LATERAL public.non_pickup_order_lines(p_account, p.order_id) l
  ), pieces AS (
    SELECT n.case_id, n.order_id, n.line_number, u.item_index, n.quantity, n.line_count, n.quantity - n.verified AS pending,
           u.id AS unit_id, u.product_name, u.unit_price
      FROM lines n JOIN public.non_pickup_recovered_units u ON u.account_id = p_account AND u.case_id = n.case_id AND u.line_number = n.line_number
    UNION ALL
    SELECT n.case_id, n.order_id, n.line_number,
           (SELECT min(g.i) FROM generate_series(1, n.quantity) g(i) WHERE NOT EXISTS (
              SELECT 1 FROM public.non_pickup_recovered_units u WHERE u.account_id = p_account AND u.case_id = n.case_id
                 AND u.line_number = n.line_number AND u.item_index = g.i)),
           n.quantity, n.line_count, n.quantity - n.verified, NULL::uuid, n.product_name, n.unit_price
      FROM lines n WHERE n.verified < n.quantity
  )
  SELECT x.case_id, x.order_id, u.id, COALESCE(u.row_version, 0),
         CASE WHEN u.id IS NULL THEN 'returned'
              WHEN u.status = 'reserved' AND h.expires_at <= clock_timestamp() THEN 'available'
              ELSE u.status END,
         o.customer_name::text, x.product_name::text, x.unit_price,
         u.unit_condition, u.product_matches,
         CASE WHEN h.expires_at > clock_timestamp() THEN h.held_for END,
         CASE WHEN h.expires_at > clock_timestamp() THEN h.expires_at END,
         CASE WHEN p.version IS NOT NULL THEN jsonb_build_object('version', p.version, 'negotiated_price', p.negotiated_price,
           'original_price', p.original_price, 'expenses', p.expenses, 'expenses_total', p.expenses_total, 'new_order_id', p.new_order_id,
           'note', p.note, 'actor_name', p.actor_name, 'created_at', p.created_at) END,
         CASE WHEN u.id IS NOT NULL THEN public.non_pickup_unit_blockers(p_account, u.id) ELSE ARRAY['not_verified', 'authorization_pending'] END,
         x.line_number, x.item_index, x.quantity, x.line_count, x.pending
    FROM pieces x
    JOIN public.order_confirmations o ON o.account_id = p_account AND o.id = x.order_id
    LEFT JOIN public.non_pickup_recovered_units u ON u.account_id = p_account AND u.id = x.unit_id
    LEFT JOIN public.non_pickup_unit_reservations h ON h.account_id = p_account AND h.unit_id = u.id AND h.status = 'held'
    LEFT JOIN LATERAL (SELECT * FROM public.non_pickup_resale_proposals r WHERE r.account_id = p_account AND r.unit_id = u.id
                        ORDER BY r.version DESC LIMIT 1) p ON TRUE
   ORDER BY x.case_id DESC, x.line_number, x.item_index;
END $$;

ALTER FUNCTION public.verify_non_pickup_unit(UUID, UUID, UUID, TEXT, INTEGER, BOOLEAN, TEXT, TEXT, INTEGER, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.verify_non_pickup_unit(UUID, UUID, UUID, TEXT, INTEGER, BOOLEAN, TEXT, TEXT, INTEGER, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_non_pickup_unit(UUID, UUID, UUID, TEXT, INTEGER, BOOLEAN, TEXT, TEXT, INTEGER, INTEGER) TO service_role;
ALTER FUNCTION public.list_non_pickup_units(UUID, UUID, UUID, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.list_non_pickup_units(UUID, UUID, UUID, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_non_pickup_units(UUID, UUID, UUID, INTEGER) TO service_role;
