-- Synthetic reproduction of the three orders corrected by hand in the sheet (same ids, shapes and amounts; invented people).
-- Runs the REAL release script twice and prints the resulting state for snapshot-historical.qa.test.ts. Ends in ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;
CREATE TEMP TABLE f (acc uuid, actor uuid) ON COMMIT DROP;
DO $$
DECLARE u uuid := gen_random_uuid(); acc uuid; o record;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'snap-hist-qa@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = u;
  INSERT INTO f VALUES (acc, u);
  INSERT INTO audio_guide_products (account_id, product_key, display_name) VALUES (acc, 'guitarra qa', 'guitarra acústica VOZZEX');
  INSERT INTO order_sheet_destinations (account_id, spreadsheet_id, enabled) VALUES (acc, repeat('H', 30), true);
END $$;

ALTER TABLE order_confirmations DISABLE TRIGGER order_sheet_snapshot_capture;  -- confirmed before the snapshot existed
INSERT INTO order_confirmations (id, account_id, confirmed_at, customer_name, dni, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, acknowledged_at)
SELECT v.id::uuid, f.acc, v.at::timestamptz, v.name, v.dni, '900000000', v.product, v.qty, v.price, 'Destino Editado', 'Seller', 'Seller', v.id, 'acknowledged', now()
  FROM f, (VALUES
    ('99c21ab6-cd91-4b9f-a4b8-83a3e0575029', '2026-12-16T16:31:07Z', 'Nombre Editado A', '00000001', E'1 x guitarra acústica VOZZEX, color rojo\n1 x correa', 2, 190),
    ('e5e68cc7-8212-41a2-9ddc-5bffe77367d2', '2026-12-16T16:33:08Z', 'Nombre Editado B', '00000002', E'1 x guitarra acústica VOZZEX, color natural\n1 x correa\n1 x capotraste\n1 x juego de guitarras de guitarra\n1 x Afinador', 5, 250),
    ('b5aac0f9-2b13-4480-ae71-7c4f71f5cebb', '2026-12-16T16:37:07Z', 'Nombre Editado C', '00000003', 'guitarra acústica VOZZEX color rojo', 1, 170)
  ) AS v(id, at, name, dni, product, qty, price);
ALTER TABLE order_confirmations ENABLE TRIGGER order_sheet_snapshot_capture;
INSERT INTO order_confirmation_items (order_id, account_id, line_number, product_name, quantity, unit_price)
SELECT v.id::uuid, f.acc, v.line, v.name, 1, v.price FROM f, (VALUES
  ('99c21ab6-cd91-4b9f-a4b8-83a3e0575029', 1, 'guitarra acústica VOZZEX, color rojo', 170),
  ('99c21ab6-cd91-4b9f-a4b8-83a3e0575029', 2, 'correa', 20),
  ('e5e68cc7-8212-41a2-9ddc-5bffe77367d2', 1, 'guitarra acústica VOZZEX, color natural', 170),
  ('e5e68cc7-8212-41a2-9ddc-5bffe77367d2', 2, 'correa', 10),
  ('e5e68cc7-8212-41a2-9ddc-5bffe77367d2', 3, 'capotraste', 20),
  ('e5e68cc7-8212-41a2-9ddc-5bffe77367d2', 4, 'juego de guitarras de guitarra', 30),
  ('e5e68cc7-8212-41a2-9ddc-5bffe77367d2', 5, 'Afinador', 20)) AS v(id, line, name, price);
-- the audit trail as production recorded it: every one of the three has a product edit; only 99c changed the total
INSERT INTO order_edits (account_id, order_id, actor_user_id, actor_name, reason, changes)
SELECT f.acc, v.id::uuid, f.actor, 'QA', 'qa', v.changes::jsonb FROM f, (VALUES
  ('99c21ab6-cd91-4b9f-a4b8-83a3e0575029', '{"product":{"old":"guitarra acústica VOZZEX","new":"x"},"quantity":{"old":1,"new":2},"total":{"old":180,"new":190},"items":{"old":[],"new":[]},"destination":{"old":"Destino Original","new":"Destino Editado"}}'),
  ('e5e68cc7-8212-41a2-9ddc-5bffe77367d2', '{"product":{"old":"guitarra acústica VOZZEX","new":"x"},"quantity":{"old":1,"new":5},"items":{"old":[],"new":[]},"destination":{"old":"Destino Original","new":"Destino Editado"}}'),
  ('b5aac0f9-2b13-4480-ae71-7c4f71f5cebb', '{"product":{"old":"guitarra acústica VOZZEX","new":"guitarra acústica VOZZEX color rojo"},"destination":{"old":"Destino Original","new":"Destino Editado"}}')
  ) AS v(id, changes);
INSERT INTO order_total_corrections (account_id, order_id, old_total, new_total, reason, actor_user_id)
SELECT acc, '99c21ab6-cd91-4b9f-a4b8-83a3e0575029', 180, 190, 'qa', actor FROM f;
INSERT INTO order_sheet_exports (order_id, account_id, status, exported_lines, exported_units, exported_total, exported_at)
SELECT o.id, o.account_id, 'exported', n.lines, o.quantity, o.price, now() + interval '1 minute'
  FROM f JOIN order_confirmations o ON o.account_id = f.acc,
       LATERAL (SELECT GREATEST(count(*), 1) AS lines FROM order_confirmation_items i WHERE i.order_id = o.id) n;

CREATE TEMP TABLE operational ON COMMIT DROP AS
  SELECT md5(concat((SELECT string_agg(o::text, ',' ORDER BY id) FROM order_confirmations o, f WHERE o.account_id = f.acc),
                    (SELECT string_agg(i::text, ',' ORDER BY order_id, line_number) FROM order_confirmation_items i, f WHERE i.account_id = f.acc),
                    (SELECT string_agg(e::text, ',' ORDER BY order_id) FROM order_edits e, f WHERE e.account_id = f.acc))) AS h;
CREATE TEMP VIEW state AS
  SELECT md5(concat((SELECT string_agg(s::text, ',' ORDER BY order_id) FROM order_sheet_snapshots s, f WHERE s.account_id = f.acc),
                    (SELECT string_agg(x::text, ',' ORDER BY order_id) FROM order_sheet_exports x, f WHERE x.account_id = f.acc),
                    (SELECT string_agg(e::text, ',' ORDER BY id) FROM order_sheet_events e, f WHERE e.account_id = f.acc))) AS h;

-- {{HISTORICAL_SCRIPT}}
CREATE TEMP TABLE first_run ON COMMIT DROP AS SELECT h FROM state;
-- {{HISTORICAL_SCRIPT}}
DO $$
BEGIN
  IF (SELECT h FROM state) <> (SELECT h FROM first_run) THEN RAISE EXCEPTION 'second run changed something'; END IF;
  IF (SELECT count(*) FROM order_sheet_events e, f WHERE e.account_id = f.acc AND e.event = 'historical_correction') <> 3 THEN RAISE EXCEPTION 'expected one audit event per order'; END IF;
  IF (SELECT md5(concat((SELECT string_agg(o::text, ',' ORDER BY id) FROM order_confirmations o, f WHERE o.account_id = f.acc),
                        (SELECT string_agg(i::text, ',' ORDER BY order_id, line_number) FROM order_confirmation_items i, f WHERE i.account_id = f.acc),
                        (SELECT string_agg(e::text, ',' ORDER BY order_id) FROM order_edits e, f WHERE e.account_id = f.acc)))) <> (SELECT h FROM operational)
    THEN RAISE EXCEPTION 'operational data changed'; END IF;
END $$;

SELECT 'FIXTURE='::text || jsonb_build_object(
  'account', f.acc,
  'order_sheet_destinations', (SELECT jsonb_agg(to_jsonb(d)) FROM order_sheet_destinations d WHERE d.account_id = f.acc),
  'order_confirmations', (SELECT jsonb_agg(to_jsonb(o) ORDER BY o.id) FROM order_confirmations o WHERE o.account_id = f.acc),
  'order_confirmation_items', (SELECT jsonb_agg(to_jsonb(i) ORDER BY i.order_id, i.line_number) FROM order_confirmation_items i WHERE i.account_id = f.acc),
  'order_sheet_exclusions', '[]'::jsonb,
  'order_sheet_exports', (SELECT jsonb_agg(to_jsonb(x)) FROM order_sheet_exports x WHERE x.account_id = f.acc),
  'order_sheet_snapshots', (SELECT jsonb_agg(to_jsonb(s)) FROM order_sheet_snapshots s WHERE s.account_id = f.acc))
  FROM f;
ROLLBACK;
