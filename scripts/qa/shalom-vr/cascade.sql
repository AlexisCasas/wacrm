-- SHALOM-VR-07: audit stays append-only, cascades of a removed account/order work, destination limit 150. Everything is rolled back.
BEGIN;
\ir fixture.sql
DO $$
DECLARE f record; ctl record; act record; v_err text;
BEGIN
  SELECT * INTO f FROM pg_temp.vr_fixture('casc','authorized');
  BEGIN UPDATE public.order_voucher_destination_authorizations SET reason='motivo cambiado luego' WHERE order_id=f.ord; RAISE EXCEPTION 'update accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN DELETE FROM public.order_voucher_destination_authorizations WHERE order_id=f.ord; RAISE EXCEPTION 'direct delete accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN DELETE FROM public.order_voucher_replacement_candidates WHERE id=f.cand; RAISE EXCEPTION 'candidate delete accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RAISE NOTICE 'PASS CASCADE-1: update, direct delete and candidate delete are still refused while the order exists';

  -- negative control: the VR-05 guard as shipped blocks the cascade (the redefinition is rolled back by the block)
  BEGIN
    CREATE OR REPLACE FUNCTION public.order_vr_destination_audit_guard() RETURNS trigger LANGUAGE plpgsql AS
      'BEGIN RAISE EXCEPTION ''voucher destination approvals are append-only'' USING ERRCODE=''42501''; END';
    DELETE FROM public.order_confirmations WHERE id=f.ord;
    RAISE EXCEPTION 'control: the old guard did not block the cascade';
  EXCEPTION WHEN insufficient_privilege THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    IF v_err NOT LIKE '%destination approvals%' THEN RAISE EXCEPTION 'control failed for another reason: %', v_err; END IF;
  END;
  RAISE NOTICE 'PASS CASCADE-2: reproduced the finding with the VR-05 guard';

  DELETE FROM public.order_confirmations WHERE id=f.ord;
  IF EXISTS(SELECT 1 FROM public.order_voucher_destination_authorizations WHERE order_id=f.ord)
     OR EXISTS(SELECT 1 FROM public.order_voucher_replacement_candidates WHERE order_id=f.ord) THEN RAISE EXCEPTION 'orphans left'; END IF;
  RAISE NOTICE 'PASS CASCADE-3: deleting an order with an authorization works';

  SELECT * INTO ctl FROM pg_temp.vr_fixture('control','plain');
  DELETE FROM public.accounts WHERE id=ctl.acc;
  RAISE NOTICE 'PASS CASCADE-4: control account without VR data is deletable';
  SELECT * INTO act FROM pg_temp.vr_fixture('full','activated');
  DELETE FROM public.accounts WHERE id=act.acc;
  IF EXISTS(SELECT 1 FROM public.order_voucher_destination_authorizations WHERE account_id=act.acc)
     OR EXISTS(SELECT 1 FROM public.order_voucher_replacement_activations WHERE account_id=act.acc) THEN RAISE EXCEPTION 'orphans left'; END IF;
  RAISE NOTICE 'PASS CASCADE-5: deleting an account with an activated, authorized replacement works';

  SELECT * INTO f FROM pg_temp.vr_fixture('limit','reviewed');
  IF public.review_shalom_voucher_replacement(f.acc,f.sup,f.ord,f.cand,'11223344','LIM1',repeat('D',151),2)->>'reason' IS DISTINCT FROM 'invalid_identifiers'
     THEN RAISE EXCEPTION '151 accepted by the RPC'; END IF;
  BEGIN UPDATE public.order_voucher_replacement_candidates SET reviewed_destination=repeat('D',151) WHERE id=f.cand; RAISE EXCEPTION '151 accepted by the table';
  EXCEPTION WHEN check_violation THEN NULL; END;
  IF public.review_shalom_voucher_replacement(f.acc,f.sup,f.ord,f.cand,'11223344','LIM1',repeat('D',150),2)->>'ok' IS DISTINCT FROM 'true'
     THEN RAISE EXCEPTION '150 refused'; END IF;
  RAISE NOTICE 'PASS DEST-150-SQL: 150 accepted, 151 refused by RPC and table';
END $$;
ROLLBACK;
