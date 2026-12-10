-- Recipient phone of an order (the pickup person on the carrier ticket), kept APART from the WhatsApp phone of the order.
-- Additive only: no existing row, column, trigger or function body other than the search RPC is changed.
-- order_confirmations.phone (the customer's WhatsApp copy, frozen by order_confirmations_freeze) is NOT touched.

CREATE TABLE IF NOT EXISTS public.order_recipient_phones (
  order_id      UUID PRIMARY KEY,
  account_id    UUID NOT NULL,
  phone         TEXT NOT NULL,
  phone_digits  TEXT GENERATED ALWAYS AS (public.order_phone_digits(phone)) STORED,
  set_by        UUID NOT NULL,
  set_by_name   TEXT NOT NULL,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT order_recipient_phones_order_fk
    FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT order_recipient_phones_form CHECK (btrim(phone) <> '' AND char_length(phone) <= 40 AND char_length(public.order_phone_digits(phone)) BETWEEN 8 AND 15)
);

CREATE INDEX IF NOT EXISTS order_recipient_phones_account_digits_idx
  ON public.order_recipient_phones (account_id, phone_digits);

ALTER TABLE public.order_recipient_phones ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS order_recipient_phones_select ON public.order_recipient_phones;
CREATE POLICY order_recipient_phones_select ON public.order_recipient_phones
  FOR SELECT USING (public.is_account_member(account_id, 'agent'::public.account_role_enum));

REVOKE ALL ON public.order_recipient_phones FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.order_recipient_phones TO authenticated;
GRANT ALL ON public.order_recipient_phones TO service_role;

-- Only writer. p_phone NULL or blank removes the recipient phone. Same actor rule as the order edit RPC (logistics / supervisor profile).
CREATE OR REPLACE FUNCTION public.set_order_recipient_phone(
  p_account UUID, p_actor UUID, p_order UUID, p_phone TEXT, p_reason TEXT, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role public.operational_role_enum;
  v_account_role public.account_role_enum;
  v_name TEXT;
  v_order_phone TEXT;
  v_new TEXT := NULLIF(btrim(COALESCE(p_phone, '')), '');
  v_old TEXT;
  v_reason TEXT := NULLIF(btrim(COALESCE(p_reason, '')), '');
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_order IS NULL THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT p.operational_role, p.account_role, COALESCE(NULLIF(btrim(p.full_name), ''), NULLIF(btrim(p.email), ''), 'unknown')
    INTO v_role, v_account_role, v_name
    FROM public.profiles p WHERE p.user_id = p_actor AND p.account_id = p_account;
  IF NOT FOUND OR v_role IS NULL OR v_role NOT IN ('logistics', 'supervisor') OR v_account_role NOT IN ('owner', 'admin', 'agent') THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF v_reason IS NULL OR char_length(v_reason) > 300 THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('order_recipient_phone:' || p_order::text, 0));
  SELECT o.phone INTO v_order_phone FROM public.order_confirmations o WHERE o.id = p_order AND o.account_id = p_account;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_not_found'); END IF;
  SELECT r.phone INTO v_old FROM public.order_recipient_phones r WHERE r.order_id = p_order AND r.account_id = p_account;

  IF v_new IS NULL THEN
    IF v_old IS NULL THEN RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE); END IF;
    DELETE FROM public.order_recipient_phones WHERE order_id = p_order AND account_id = p_account;
  ELSE
    IF char_length(v_new) > 40 OR char_length(public.order_phone_digits(v_new)) NOT BETWEEN 8 AND 15 THEN
      RAISE EXCEPTION 'invalid_phone' USING ERRCODE = '22023';
    END IF;
    -- the WhatsApp phone of the order is already searchable: never store it a second time
    -- (compared on the national number: 51900000001 and 900000001 are the same phone)
    IF right(public.order_phone_digits(v_new), 9) = right(public.order_phone_digits(v_order_phone), 9) THEN
      RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'reason', 'same_as_order_phone');
    END IF;
    IF v_old IS NOT NULL AND public.order_phone_digits(v_old) = public.order_phone_digits(v_new) THEN
      RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE);
    END IF;
    INSERT INTO public.order_recipient_phones (order_id, account_id, phone, set_by, set_by_name, created_at, updated_at)
      VALUES (p_order, p_account, v_new, p_actor, v_name, p_now, p_now)
      ON CONFLICT (order_id) DO UPDATE SET phone = EXCLUDED.phone, set_by = EXCLUDED.set_by, set_by_name = EXCLUDED.set_by_name, updated_at = EXCLUDED.updated_at;
  END IF;

  INSERT INTO public.order_edits (account_id, order_id, actor_user_id, actor_name, reason, changes)
    VALUES (p_account, p_order, p_actor, v_name, v_reason,
            jsonb_build_object('recipient_phone', jsonb_build_object('old', v_old, 'new', v_new)));
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE);
END;
$$;

REVOKE ALL ON FUNCTION public.set_order_recipient_phone(UUID, UUID, UUID, TEXT, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_order_recipient_phone(UUID, UUID, UUID, TEXT, TEXT, TIMESTAMPTZ) TO service_role;

-- Same signature, same result shape, same RLS (SECURITY INVOKER). Two independent indexed lookups instead of an OR.
CREATE OR REPLACE FUNCTION public.search_order_contacts_by_phone_window(
  p_account UUID,
  p_phones TEXT[],
  p_after TIMESTAMPTZ DEFAULT NULL,
  p_before TIMESTAMPTZ DEFAULT NULL,
  p_limit INTEGER DEFAULT 101
)
RETURNS TABLE(contact_id UUID, matched_at TIMESTAMPTZ)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public
AS $$
  SELECT m.contact_id, max(m.confirmed_at) AS matched_at
  FROM (
    SELECT o.contact_id, o.confirmed_at
    FROM public.order_confirmations o
    WHERE o.account_id = p_account
      AND o.contact_id IS NOT NULL
      AND public.order_phone_digits(o.phone) = ANY(p_phones)
      AND (p_after IS NULL OR o.confirmed_at >= p_after)
      AND (p_before IS NULL OR o.confirmed_at < p_before)
    UNION ALL
    SELECT o.contact_id, o.confirmed_at
    FROM public.order_recipient_phones r
    JOIN public.order_confirmations o ON o.id = r.order_id AND o.account_id = r.account_id
    WHERE r.account_id = p_account
      AND r.phone_digits = ANY(p_phones)
      AND o.contact_id IS NOT NULL
      AND (p_after IS NULL OR o.confirmed_at >= p_after)
      AND (p_before IS NULL OR o.confirmed_at < p_before)
  ) m
  GROUP BY m.contact_id
  ORDER BY max(m.confirmed_at) DESC
  LIMIT LEAST(GREATEST(p_limit, 1), 101)
$$;

REVOKE ALL ON FUNCTION public.search_order_contacts_by_phone_window(UUID, TEXT[], TIMESTAMPTZ, TIMESTAMPTZ, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_order_contacts_by_phone_window(UUID, TEXT[], TIMESTAMPTZ, TIMESTAMPTZ, INTEGER) TO authenticated;
