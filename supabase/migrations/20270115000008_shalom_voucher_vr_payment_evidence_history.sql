-- SHALOM-VR-11: a logistics correction must not change what Payments already accepted.
-- Replacing V1 turns it 'superseded', which would make a later correction of a payment that cites V1 fail (invalid_evidence).
-- ONLY that case is admitted: a voucher superseded by a voucher replacement AND already cited by a payment of the same order.
-- Orders without a replacement behave exactly as before. No payment, amount or balance is touched.
CREATE OR REPLACE FUNCTION public.order_payments_check_evidence(p_account UUID, p_order UUID, p_doc UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p_doc IS NULL OR EXISTS (
    SELECT 1 FROM public.order_documents d
     WHERE d.id = p_doc AND d.account_id = p_account AND d.order_id = p_order
       AND ((d.kind = 'payment_proof' AND d.status = 'active') OR (d.kind = 'voucher' AND d.status IN ('pending_review', 'validated'))
         OR (d.kind = 'voucher' AND d.status = 'superseded'
             AND EXISTS (SELECT 1 FROM public.order_voucher_replacement_activations a
                          WHERE a.account_id = p_account AND a.order_id = p_order AND a.previous_document_id = d.id)
             AND EXISTS (SELECT 1 FROM public.order_payments p
                          WHERE p.account_id = p_account AND p.order_id = p_order AND p.evidence_document_id = d.id)))
  )
$$;
ALTER FUNCTION public.order_payments_check_evidence(UUID, UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_payments_check_evidence(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;
