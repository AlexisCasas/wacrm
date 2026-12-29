-- Named exceptions to confirmed_orders_visible_from: one row shows one old order in "Pedidos confirmados" again while it is still operative.
-- Additive and inert until a row is inserted. No order, payment, logistics or conversation row is changed and confirmed_at is never touched.
-- Rows are loaded by an operator; the application only reads them (service role, scoped to the session's account).

BEGIN;
SET LOCAL lock_timeout = '3s';

CREATE TABLE IF NOT EXISTS public.confirmed_order_list_inclusions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL,
  order_id UUID NOT NULL,
  reason TEXT NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 200),
  included_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT confirmed_order_list_inclusions_one_per_order UNIQUE (account_id, order_id),
  CONSTRAINT confirmed_order_list_inclusions_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE
);

COMMENT ON TABLE public.confirmed_order_list_inclusions IS
  'Old orders shown in Confirmed Orders despite the visibility cutoff. Delete the row to hide the order again.';

ALTER TABLE public.confirmed_order_list_inclusions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.confirmed_order_list_inclusions FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.confirmed_order_list_inclusions TO service_role;

COMMIT;
