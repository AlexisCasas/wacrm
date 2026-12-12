-- RELEASE-03: an exact DNI lookup over confirmed orders, never over chat text.
-- Account + DNI exact matches, no backfill, no RLS or data changes.
CREATE INDEX IF NOT EXISTS order_confirmations_account_dni_exact_idx
  ON public.order_confirmations (account_id, dni, confirmed_at DESC)
  WHERE dni IS NOT NULL;
