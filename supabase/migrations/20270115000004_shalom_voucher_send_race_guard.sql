-- SHALOM-VR-06: ensure a manual voucher/summary claim cannot race V2 activation.
-- ONLY opted-in accounts; additive, NO existing RPC body, owner or ACL changes.
-- Activation takes public.order_logistics_lock before checking in-flight sends.
-- This trigger takes that SAME lock BEFORE admitting claimed/sending ledger rows.
-- If activation commits first, a stale V1 claim fails; if claim commits first,
-- activation sees claimed/sending and refuses. Every old sent notice remains.
CREATE OR REPLACE FUNCTION public.guard_current_customer_voucher_claim()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status NOT IN ('claimed', 'sending') OR NEW.kind NOT IN ('voucher', 'summary') THEN
    RETURN NEW;
  END IF;
  IF NOT COALESCE((SELECT shalom_voucher_replacement_enabled
                    FROM public.order_logistics_settings WHERE account_id=NEW.account_id),false) THEN
    RETURN NEW;
  END IF;

  PERFORM public.order_logistics_lock(NEW.order_id);
  IF NOT EXISTS (
    SELECT 1 FROM public.order_logistics l
    JOIN public.order_documents d
      ON d.id=l.voucher_document_id AND d.account_id=l.account_id AND d.order_id=l.order_id
    WHERE l.order_id=NEW.order_id AND l.account_id=NEW.account_id
      AND l.voucher_document_id=NEW.voucher_document_id
      AND d.kind='voucher' AND d.status='validated'
  ) THEN
    RAISE EXCEPTION 'stale_customer_voucher' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
ALTER FUNCTION public.guard_current_customer_voucher_claim() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_current_customer_voucher_claim()
  FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS order_customer_voucher_claim_current ON public.order_customer_template_dispatches;
CREATE TRIGGER order_customer_voucher_claim_current
  BEFORE INSERT OR UPDATE OF status ON public.order_customer_template_dispatches
  FOR EACH ROW EXECUTE FUNCTION public.guard_current_customer_voucher_claim();
