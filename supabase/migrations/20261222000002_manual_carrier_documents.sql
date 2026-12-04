-- WACRM / other carriers: shipping documents for explicitly manual tracking.
-- ADDITIVE. This table is separate from order_documents vouchers, OCR, payments,
-- Shalom shipment tracking and packaging. No existing function is replaced.
-- Do not apply outside isolated QA without a release gate and approval.
BEGIN;

CREATE TABLE IF NOT EXISTS public.order_manual_carrier_documents (
  id uuid PRIMARY KEY,
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id uuid NOT NULL,
  request_key text NOT NULL,
  storage_bucket text NOT NULL DEFAULT 'order-docs',
  storage_path text NOT NULL,
  original_filename text NOT NULL,
  mime_type text NOT NULL,
  size_bytes bigint NOT NULL,
  content_hash text NOT NULL,
  uploaded_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT manual_carrier_documents_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT manual_carrier_documents_request_key_unique UNIQUE (account_id, request_key),
  CONSTRAINT manual_carrier_documents_request_key_check
    CHECK (request_key ~ '^[A-Za-z0-9._:-]{1,100}$'),
  CONSTRAINT manual_carrier_documents_bucket_check CHECK (storage_bucket = 'order-docs'),
  CONSTRAINT manual_carrier_documents_storage_path_check CHECK (
    storage_path LIKE ('account-' || account_id::text || '/orders/' || order_id::text || '/manual-carrier/%')
    AND char_length(storage_path) <= 600
  ),
  CONSTRAINT manual_carrier_documents_mime_check CHECK (
    mime_type IN ('image/jpeg', 'image/png', 'image/webp', 'application/pdf')
  ),
  CONSTRAINT manual_carrier_documents_file_check CHECK (
    size_bytes > 0 AND size_bytes <= 8388608
    AND btrim(original_filename) <> '' AND char_length(original_filename) <= 200
    AND content_hash ~ '^[a-f0-9]{64}$'
  )
);
CREATE INDEX IF NOT EXISTS manual_carrier_documents_order_idx
  ON public.order_manual_carrier_documents (account_id, order_id, created_at DESC);

ALTER TABLE public.order_manual_carrier_documents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_carrier_documents FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.order_manual_carrier_documents TO authenticated, service_role;
GRANT INSERT ON public.order_manual_carrier_documents TO service_role;
CREATE POLICY manual_carrier_documents_read ON public.order_manual_carrier_documents
  FOR SELECT USING (public.order_logistics_access(account_id));

-- Service-role-only; the server must derive p_actor and p_account from a verified session.
-- This RPC registers storage metadata only. It NEVER sends messages, starts OCR,
-- validates a voucher, advances logistics or modifies financial rows.
CREATE OR REPLACE FUNCTION public.register_manual_carrier_document(
  p_account uuid,
  p_actor uuid,
  p_order uuid,
  p_doc_id uuid,
  p_request_key text,
  p_storage_path text,
  p_filename text,
  p_mime text,
  p_size bigint,
  p_hash text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing public.order_manual_carrier_documents%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);

  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes m
     WHERE m.account_id = p_account AND m.order_id = p_order AND m.tracking_mode = 'manual'
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manual_mode_required');
  END IF;

  SELECT * INTO v_existing
    FROM public.order_manual_carrier_documents d
   WHERE d.account_id = p_account AND d.request_key = p_request_key;
  IF FOUND THEN
    IF v_existing.order_id = p_order AND v_existing.content_hash = p_hash THEN
      RETURN jsonb_build_object('ok', true, 'created', false, 'document_id', v_existing.id);
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', 'request_key_conflict');
  END IF;

  IF p_doc_id IS NULL OR p_request_key IS NULL
     OR p_request_key !~ '^[A-Za-z0-9._:-]{1,100}$'
     OR p_storage_path IS NULL OR p_storage_path NOT LIKE
        ('account-' || p_account::text || '/orders/' || p_order::text || '/manual-carrier/%')
     OR char_length(p_storage_path) > 600
     OR p_filename IS NULL OR btrim(p_filename) = '' OR char_length(p_filename) > 200
     OR p_mime IS NULL OR p_mime NOT IN ('image/jpeg', 'image/png', 'image/webp', 'application/pdf')
     OR p_size IS NULL OR p_size < 1 OR p_size > 8388608
     OR p_hash IS NULL OR p_hash !~ '^[a-f0-9]{64}$' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_document');
  END IF;

  INSERT INTO public.order_manual_carrier_documents
    (id, account_id, order_id, request_key, storage_path, original_filename, mime_type,
     size_bytes, content_hash, uploaded_by)
  VALUES (p_doc_id, p_account, p_order, p_request_key, p_storage_path, p_filename,
          p_mime, p_size, p_hash, p_actor);
  RETURN jsonb_build_object('ok', true, 'created', true, 'document_id', p_doc_id);
END;
$$;
ALTER FUNCTION public.register_manual_carrier_document(
  uuid,uuid,uuid,uuid,text,text,text,text,bigint,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.register_manual_carrier_document(
  uuid,uuid,uuid,uuid,text,text,text,text,bigint,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.register_manual_carrier_document(
  uuid,uuid,uuid,uuid,text,text,text,text,bigint,text) TO service_role;

COMMENT ON TABLE public.order_manual_carrier_documents IS
  'Manually uploaded carrier shipping receipts (Olva / other carriers), independent of payment vouchers and Shalom OCR.';

COMMIT;
