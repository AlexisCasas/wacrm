-- Immutable snapshot of what was SOLD: the data the Sheets export sends, taken in the confirmation transaction.
-- Logistics keeps editing order_confirmations / order_confirmation_items as before; the export, its retries and the
-- reconciliation read this snapshot whenever one exists. Orders confirmed before this migration have none and keep
-- the previous behaviour (no bulk backfill: current data may already contain later edits).

CREATE TABLE IF NOT EXISTS public.order_sheet_snapshots (
  order_id UUID PRIMARY KEY,
  account_id UUID NOT NULL,
  source TEXT NOT NULL CHECK (source IN ('confirmation', 'historical_correction')),
  order_data JSONB NOT NULL CHECK (jsonb_typeof(order_data) = 'object'),
  items JSONB NOT NULL CHECK (jsonb_typeof(items) = 'array'),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT order_sheet_snapshots_parent_fkey FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS order_sheet_snapshots_account_idx ON public.order_sheet_snapshots (account_id, order_id);

ALTER TABLE public.order_sheet_snapshots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_sheet_snapshots FROM PUBLIC, anon, authenticated, service_role;
-- read only for the worker: rows are written by the SECURITY DEFINER functions below and never changed
GRANT SELECT ON public.order_sheet_snapshots TO service_role;

CREATE OR REPLACE FUNCTION public.order_sheet_snapshots_immutable()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION 'a sales snapshot is immutable';
END $$;
DROP TRIGGER IF EXISTS order_sheet_snapshots_immutable ON public.order_sheet_snapshots;
CREATE TRIGGER order_sheet_snapshots_immutable BEFORE UPDATE ON public.order_sheet_snapshots
  FOR EACH ROW EXECUTE FUNCTION public.order_sheet_snapshots_immutable();

-- The columns the exporter projects (keep in step with OrderInput in src/lib/orders/sheets/layout.ts).
CREATE OR REPLACE FUNCTION public.order_sheet_order_data(o public.order_confirmations)
RETURNS JSONB LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT jsonb_build_object('id', o.id, 'account_id', o.account_id, 'confirmed_at', o.confirmed_at, 'customer_name', o.customer_name,
    'dni', o.dni, 'phone', o.phone, 'product', o.product, 'quantity', o.quantity, 'price', o.price,
    'order_description', o.order_description, 'agency', o.agency, 'destination', o.destination, 'seller_name', o.seller_name,
    'order_status', o.order_status, 'department', o.department)
$$;

-- DEFERRED to commit: the confirmation inserts the header first and its lines afterwards, in the same transaction.
CREATE OR REPLACE FUNCTION public.order_sheet_snapshot_capture()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO order_sheet_snapshots (order_id, account_id, source, order_data, items)
  SELECT NEW.id, NEW.account_id, 'confirmation', order_sheet_order_data(NEW),
         COALESCE((SELECT jsonb_agg(jsonb_build_object('line_number', i.line_number, 'catalog_product_id', i.catalog_product_id,
                     'product_name', i.product_name, 'quantity', i.quantity, 'unit_price', i.unit_price, 'subtotal', i.subtotal) ORDER BY i.line_number)
                     FROM order_confirmation_items i WHERE i.order_id = NEW.id AND i.account_id = NEW.account_id), '[]'::JSONB)
   WHERE EXISTS (SELECT 1 FROM order_confirmations c WHERE c.id = NEW.id)
  ON CONFLICT (order_id) DO NOTHING;
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS order_sheet_snapshot_capture ON public.order_confirmations;
CREATE CONSTRAINT TRIGGER order_sheet_snapshot_capture AFTER INSERT ON public.order_confirmations
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.order_sheet_snapshot_capture();

-- Operator action for ONE already exported order that had no structured lines when it was confirmed: rebuilds its snapshot
-- from the audit trail. Product, quantity and total are the confirmed ones (first recorded `old` value); every other column is
-- what the row carried when it was exported. Idempotent. Records an event; never touches the order, its lines, edits or payments.
CREATE OR REPLACE FUNCTION public.order_sheet_snapshot_historical(p_order UUID)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  o public.order_confirmations%ROWTYPE; x public.order_sheet_exports%ROWTYPE; data JSONB; k TEXT; was JSONB;
  qty INTEGER; total NUMERIC(12,2); product TEXT;
BEGIN
  SELECT * INTO o FROM order_confirmations WHERE id = p_order FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'order_not_found'; END IF;
  IF EXISTS (SELECT 1 FROM order_sheet_snapshots s WHERE s.order_id = p_order) THEN RETURN 'already_has_snapshot'; END IF;
  SELECT * INTO x FROM order_sheet_exports WHERE order_id = p_order AND status = 'exported' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'order_not_exported'; END IF;
  -- structured lines at confirmation time cannot be rebuilt from the header: refuse instead of guessing
  IF COALESCE((SELECT jsonb_array_length(e.changes#>'{items,old}') FROM order_edits e
                WHERE e.order_id = p_order AND e.changes ? 'items' ORDER BY e.created_at LIMIT 1),
              (SELECT count(*) FROM order_confirmation_items i WHERE i.order_id = p_order)) > 0 THEN
    RAISE EXCEPTION 'structured_at_confirmation';
  END IF;

  data := order_sheet_order_data(o);
  FOREACH k IN ARRAY ARRAY['customer_name','dni','phone','order_description','agency','destination','department','seller'] LOOP
    SELECT e.changes->k->'old' INTO was FROM order_edits e
     WHERE e.order_id = p_order AND e.created_at > x.exported_at AND e.changes ? k ORDER BY e.created_at LIMIT 1;
    IF FOUND THEN data := jsonb_set(data, ARRAY[CASE WHEN k = 'seller' THEN 'seller_name' ELSE k END], COALESCE(was, 'null'::JSONB)); END IF;
  END LOOP;
  product := COALESCE((SELECT e.changes#>>'{product,old}' FROM order_edits e WHERE e.order_id = p_order AND e.changes ? 'product' ORDER BY e.created_at LIMIT 1), o.product);
  qty := COALESCE((SELECT (e.changes#>>'{quantity,old}')::INTEGER FROM order_edits e WHERE e.order_id = p_order AND e.changes ? 'quantity' ORDER BY e.created_at LIMIT 1), o.quantity);
  total := COALESCE((SELECT c.old_total FROM order_total_corrections c WHERE c.order_id = p_order ORDER BY c.created_at LIMIT 1), o.price);
  -- never freeze a free-text variant as the sold product: it must be, exactly, an active name of the account's catalogue
  IF NOT EXISTS (SELECT 1 FROM audio_guide_products c WHERE c.account_id = o.account_id AND c.active AND btrim(c.display_name) = product) THEN
    RAISE EXCEPTION 'product_not_in_catalogue';
  END IF;
  data := data || jsonb_build_object('product', product, 'quantity', qty, 'price', total);

  INSERT INTO order_sheet_snapshots (order_id, account_id, source, order_data, items) VALUES (p_order, o.account_id, 'historical_correction', data, '[]'::JSONB);
  INSERT INTO order_sheet_events (account_id, order_id, event, code, detail) VALUES (o.account_id, p_order, 'historical_correction', 'confirmed_values',
    jsonb_build_object('before', jsonb_build_object('lines', x.exported_lines, 'units', x.exported_units, 'total', x.exported_total),
                       'after', jsonb_build_object('lines', 1, 'units', qty, 'total', total)));
  UPDATE order_sheet_exports SET exported_lines = 1, exported_units = qty, exported_total = total, updated_at = NOW() WHERE order_id = p_order;
  RETURN 'snapshot_created';
END $$;

REVOKE ALL ON FUNCTION public.order_sheet_snapshots_immutable(), public.order_sheet_order_data(public.order_confirmations),
  public.order_sheet_snapshot_capture(), public.order_sheet_snapshot_historical(UUID) FROM PUBLIC, anon, authenticated, service_role;
