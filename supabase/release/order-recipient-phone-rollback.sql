-- Rollback of 20270125000000_order_recipient_phone.sql. Restores the previous search RPC body, then removes the writer and the table.
-- Recipient phones stored meanwhile are lost (they live only in order_recipient_phones; order_edits keeps the audit trail).
BEGIN;
CREATE OR REPLACE FUNCTION public.search_order_contacts_by_phone_window(
  p_account UUID, p_phones TEXT[], p_after TIMESTAMPTZ DEFAULT NULL, p_before TIMESTAMPTZ DEFAULT NULL, p_limit INTEGER DEFAULT 101
) RETURNS TABLE(contact_id UUID, matched_at TIMESTAMPTZ)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public
AS $$
  SELECT o.contact_id, max(o.confirmed_at) AS matched_at
  FROM public.order_confirmations o
  WHERE o.account_id = p_account
    AND o.contact_id IS NOT NULL
    AND public.order_phone_digits(o.phone) = ANY(p_phones)
    AND (p_after IS NULL OR o.confirmed_at >= p_after)
    AND (p_before IS NULL OR o.confirmed_at < p_before)
  GROUP BY o.contact_id
  ORDER BY max(o.confirmed_at) DESC
  LIMIT LEAST(GREATEST(p_limit, 1), 101)
$$;
DROP FUNCTION IF EXISTS public.set_order_recipient_phone(UUID, UUID, UUID, TEXT, TEXT, TIMESTAMPTZ);
DROP TABLE IF EXISTS public.order_recipient_phones;
COMMIT;
