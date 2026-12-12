-- Synthetic QA ONLY. Fail after the closing operation tries to insert its receipt,
-- proving payment + routing + closure rollback. Never include in a release migration.
CREATE FUNCTION public.fin02_qa_force_failure() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.order_confirmations o WHERE o.id=NEW.order_id AND o.account_id=NEW.account_id AND o.price=123.47) THEN
    RAISE EXCEPTION 'fin02_qa_forced_failure';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER fin02_qa_force_failure BEFORE INSERT ON public.fin02_close_receipts
FOR EACH ROW EXECUTE FUNCTION public.fin02_qa_force_failure();
