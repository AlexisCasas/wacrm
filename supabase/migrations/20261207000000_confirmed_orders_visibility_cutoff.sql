-- Additive, inert-by-default visibility configuration for confirmed orders.
-- Never deletes or updates orders, contacts, chats, payments, messages or logistics.
-- DO NOT set a cutoff until the exact Inkaclick account UUID is verified.
ALTER TABLE public.order_integration_settings
  ADD COLUMN IF NOT EXISTS confirmed_orders_visible_from TIMESTAMPTZ NULL;

COMMENT ON COLUMN public.order_integration_settings.confirmed_orders_visible_from IS
  'Fixed per-account confirmed_at cutoff for /confirmed-orders list ONLY. NULL keeps all records visible.';
