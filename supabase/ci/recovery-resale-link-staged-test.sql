-- F3-04C structural review: synthetic schema checks only; never a real resale.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/recovered_physical_reservations_DRAFT.sql
\i supabase/staged/recovery_resale_link_DRAFT.sql
DO $f304c$
DECLARE
  r TEXT; op TEXT;
BEGIN
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid='public.recovery_resale_links'::regclass)
    THEN RAISE EXCEPTION 'F3-04C RLS not enabled'; END IF;
  IF EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='recovery_resale_links')
    THEN RAISE EXCEPTION 'F3-04C unexpected RLS policy'; END IF;
  FOREACH r IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
    FOREACH op IN ARRAY ARRAY['SELECT','INSERT','UPDATE','DELETE'] LOOP
      IF has_table_privilege(r,'public.recovery_resale_links',op)
        THEN RAISE EXCEPTION 'F3-04C unexpected % privilege: %',op,r; END IF;
    END LOOP;
  END LOOP;
  IF (SELECT count(*) FROM pg_constraint WHERE conrelid='public.recovery_resale_links'::regclass
    AND conname IN ('f304c_original_order','f304c_new_order',
      'f304c_unit_original_order','f304c_reservation_same_unit') AND contype='f') <> 4
    THEN RAISE EXCEPTION 'F3-04C missing scoped relationships'; END IF;
  IF (SELECT count(*) FROM pg_constraint WHERE conrelid='public.recovery_resale_links'::regclass
    AND conname IN ('f304c_one_new_order','f304c_one_reservation_link',
      'f304c_one_physical_unit_link','f304c_idempotent') AND contype='u') <> 4
    THEN RAISE EXCEPTION 'F3-04C missing exclusive linkage'; END IF;
  IF NOT EXISTS(SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.recovery_resale_links'::regclass
      AND tgname='f304c_resale_link_preflight' AND NOT tgisinternal)
    THEN RAISE EXCEPTION 'F3-04C missing eligibility preflight'; END IF;
  IF NOT EXISTS(SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.recovery_resale_links'::regclass
      AND tgname='f304c_resale_link_immutable' AND NOT tgisinternal)
    THEN RAISE EXCEPTION 'F3-04C missing immutable trigger'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_class v JOIN pg_namespace n ON n.oid=v.relnamespace
    WHERE n.nspname='public' AND v.relname='f304c_resale_link_reconciliation'
      AND v.relkind='v' AND COALESCE(v.reloptions,'{}'::text[]) @> ARRAY['security_invoker=true']
  ) THEN RAISE EXCEPTION 'F3-04C reconciliation view not security invoker'; END IF;
  FOREACH r IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
    IF has_table_privilege(r,'public.f304c_resale_link_reconciliation','SELECT')
      THEN RAISE EXCEPTION 'F3-04C reconciliation view leaked to %',r; END IF;
  END LOOP;
  IF to_regprocedure('public.create_recovery_resale(uuid,uuid,uuid)') IS NOT NULL
    THEN RAISE EXCEPTION 'F3-04C unexpected live resale function'; END IF;
  RAISE NOTICE 'F3_04C_ACCOUNT_ORDER_RESERVATION_INTEGRITY_PASS';
END
$f304c$;
-- Functional synthetic link contract (DDL-only, not a resale workflow).
DO $f304c_fixture$
DECLARE
  v_user UUID := gen_random_uuid();
  v_account UUID;
  v_contact UUID := gen_random_uuid();
  v_conversation UUID := gen_random_uuid();
  v_original UUID := gen_random_uuid();
  v_new UUID := gen_random_uuid();
  v_third UUID := gen_random_uuid();
  v_candidate UUID := gen_random_uuid();
  v_unit UUID := gen_random_uuid();
  v_other_unit UUID := gen_random_uuid();
  v_reservation UUID := gen_random_uuid();
  v_other_reservation UUID := gen_random_uuid();
  v_link UUID := gen_random_uuid();
  v_order_snapshot TEXT;
BEGIN
  INSERT INTO auth.users(id,email) VALUES(v_user,'f304c-link@example.invalid');
  SELECT account_id INTO v_account FROM public.profiles WHERE user_id=v_user;
  IF v_account IS NULL THEN RAISE EXCEPTION 'F3-04C missing synthetic account'; END IF;
  INSERT INTO public.contacts(id,user_id,account_id,phone,name)
    VALUES(v_contact,v_user,v_account,'51901777901','F304C synthetic');
  INSERT INTO public.conversations(id,user_id,account_id,contact_id)
    VALUES(v_conversation,v_user,v_account,v_contact);
  INSERT INTO public.order_confirmations(
    id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
    seller_name,confirmed_by_name,request_key,delivery_status
  ) VALUES
    (v_original,v_account,v_conversation,'F304C original','900007901','Synthetic product',1,10,
      'Lima','Synthetic seller','Synthetic seller','F304C-original','held'),
    (v_new,v_account,v_conversation,'F304C new','900007902','Synthetic product',1,11,
      'Lima','Synthetic seller','Synthetic seller','F304C-new','held'),
    (v_third,v_account,v_conversation,'F304C third','900007903','Synthetic product',1,12,
      'Lima','Synthetic seller','Synthetic seller','F304C-third','held');
  INSERT INTO public.recovery_candidates(
    id,account_id,order_id,shipment_id,identifier_version,destination_episode,
    guide_hash,guide_masked,reason,location,rules_version,evidence,blockers,
    status,identified_by,identified_by_name,identified_by_role,identified_at
  ) VALUES(
    v_candidate,v_account,v_original,gen_random_uuid(),1,1,
    repeat('a',64),'***21','no_pickup','at_destination',1,'{}'::jsonb,
    ARRAY['business_rules_pending']::text[],'identified',v_user,'Synthetic','logistics',clock_timestamp()
  );
  INSERT INTO public.recovered_physical_units(
    id,account_id,original_candidate_id,original_order_id,external_unit_key,
    physically_verified_quantity,custody_status,receipt_reference
  ) VALUES
    (v_unit,v_account,v_candidate,v_original,'f304c-unit-one',1,'at_warehouse',gen_random_uuid()),
    (v_other_unit,v_account,v_candidate,v_original,'f304c-unit-two',1,'at_warehouse',gen_random_uuid());
  INSERT INTO public.recovery_reservations(
    id,account_id,physical_unit_id,operation_key,status,requested_by,expires_at,reason
  ) VALUES
    (v_reservation,v_account,v_unit,'f304c-held-one','held',v_user,clock_timestamp()+INTERVAL '1 hour','synthetic linkage'),
    (v_other_reservation,v_account,v_other_unit,'f304c-held-two','held',v_user,clock_timestamp()+INTERVAL '1 hour','synthetic linkage');
  SELECT md5(string_agg(to_jsonb(o)::text,',' ORDER BY o.id))
    INTO v_order_snapshot
    FROM public.order_confirmations o
    WHERE o.account_id=v_account AND o.id IN(v_original,v_new,v_third);
  -- Test wrong reservation-unit identity BEFORE recording a valid link.
  -- Once v_unit has a linked resale, the unique physical-unit guard correctly
  -- returns 23505 first and masks the intended foreign-key rejection (23503).
  BEGIN
    INSERT INTO public.recovery_resale_links(
      account_id,original_order_id,new_order_id,physical_unit_id,reservation_id,record_key
    ) VALUES(v_account,v_original,v_third,v_unit,v_other_reservation,'f304c-link-five');
    RAISE EXCEPTION 'F3-04C mismatched reservation unit unexpectedly accepted';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
  INSERT INTO public.recovery_resale_links(
    id,account_id,original_order_id,new_order_id,physical_unit_id,
    reservation_id,record_key
  ) VALUES(v_link,v_account,v_original,v_new,v_unit,v_reservation,'f304c-link-one');
  IF (SELECT review_reason FROM public.f304c_resale_link_reconciliation
    WHERE account_id=v_account AND link_id=v_link) <> 'pending_business_reconciliation' THEN
    RAISE EXCEPTION 'F3-04C audit failed to classify valid historical link';
  END IF;
  IF (SELECT count(*) FROM public.recovery_resale_links WHERE account_id=v_account) <> 1 THEN
    RAISE EXCEPTION 'F3-04C first link missing';
  END IF;
  -- A physical location change after recording must be visible to
  -- reconciliation while never rewriting the historical sale lineage.
  UPDATE public.recovered_physical_units
    SET custody_status='quarantined' WHERE id=v_unit;
  IF (SELECT review_reason FROM public.f304c_resale_link_reconciliation
    WHERE account_id=v_account AND link_id=v_link) IS DISTINCT FROM 'custody_unverified' THEN
    RAISE EXCEPTION 'F3-04C quarantined unit not flagged for custody review';
  END IF;
  IF (SELECT count(*) FROM public.recovery_resale_links
    WHERE account_id=v_account AND id=v_link
      AND original_order_id=v_original AND new_order_id=v_new
      AND physical_unit_id=v_unit AND reservation_id=v_reservation) <> 1 THEN
    RAISE EXCEPTION 'F3-04C physical custody update altered immutable lineage';
  END IF;
  UPDATE public.recovered_physical_units
    SET custody_status='at_warehouse' WHERE id=v_unit;
  IF (SELECT review_reason FROM public.f304c_resale_link_reconciliation
    WHERE account_id=v_account AND link_id=v_link)
    IS DISTINCT FROM 'pending_business_reconciliation' THEN
    RAISE EXCEPTION 'F3-04C restored custody not reflected for review';
  END IF;

  BEGIN
    INSERT INTO public.recovery_resale_links(
      account_id,original_order_id,new_order_id,physical_unit_id,reservation_id,record_key
    ) VALUES(v_account,v_original,v_third,v_unit,v_reservation,'f304c-link-two');
    RAISE EXCEPTION 'F3-04C duplicate reservation unexpectedly linked';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.recovery_resale_links(
      account_id,original_order_id,new_order_id,physical_unit_id,reservation_id,record_key
    ) VALUES(v_account,v_original,v_new,v_other_unit,v_other_reservation,'f304c-link-three');
    RAISE EXCEPTION 'F3-04C new order linked twice';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.recovery_resale_links(
      account_id,original_order_id,new_order_id,physical_unit_id,reservation_id,record_key
    ) VALUES(v_account,v_new,v_third,v_other_unit,v_other_reservation,'f304c-link-four');
    RAISE EXCEPTION 'F3-04C mismatched original order unexpectedly accepted';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.recovery_resale_links(
      account_id,original_order_id,new_order_id,physical_unit_id,reservation_id,record_key
    ) VALUES(v_account,v_original,v_original,v_other_unit,v_other_reservation,'f304c-link-six');
    RAISE EXCEPTION 'F3-04C self-linked original order unexpectedly accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- The unused reservation stays independent of the original valid link.
  -- Even in superuser-only QA it cannot establish a draft link once released.
  UPDATE public.recovery_reservations SET status='released',released_at=clock_timestamp()
    WHERE id=v_other_reservation;
  BEGIN
    INSERT INTO public.recovery_resale_links(
      account_id,original_order_id,new_order_id,physical_unit_id,reservation_id,record_key
    ) VALUES(v_account,v_original,v_third,v_other_unit,v_other_reservation,'f304c-released');
    RAISE EXCEPTION 'F3-04C released reservation unexpectedly accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  -- A reservation still proposed has no right to support even a draft link.
  INSERT INTO public.recovery_reservations(
    account_id,physical_unit_id,operation_key,status,requested_by,reason
  ) VALUES(v_account,v_other_unit,'f304c-proposed-one','proposed',v_user,'synthetic proposal');
  BEGIN
    INSERT INTO public.recovery_resale_links(
      account_id,original_order_id,new_order_id,physical_unit_id,reservation_id,record_key
    ) SELECT v_account,v_original,v_third,v_other_unit,r.id,'f304c-proposed'
      FROM public.recovery_reservations r
      WHERE r.account_id=v_account AND r.operation_key='f304c-proposed-one';
    RAISE EXCEPTION 'F3-04C proposed reservation unexpectedly accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  -- The DDL permits an historically expired held row, but linking it is denied.
  INSERT INTO public.recovery_reservations(
    account_id,physical_unit_id,operation_key,status,requested_by,requested_at,expires_at,reason
  ) VALUES(v_account,v_other_unit,'f304c-expired-one','held',v_user,
    clock_timestamp()-INTERVAL '2 hours',clock_timestamp()-INTERVAL '1 hour','synthetic stale hold');
  BEGIN
    INSERT INTO public.recovery_resale_links(
      account_id,original_order_id,new_order_id,physical_unit_id,reservation_id,record_key
    ) SELECT v_account,v_original,v_third,v_other_unit,r.id,'f304c-expired'
      FROM public.recovery_reservations r
      WHERE r.account_id=v_account AND r.operation_key='f304c-expired-one';
    RAISE EXCEPTION 'F3-04C expired reservation unexpectedly accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    UPDATE public.recovery_resale_links SET new_order_id=v_third WHERE id=v_link;
    RAISE EXCEPTION 'F3-04C history unexpectedly updated';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    DELETE FROM public.recovery_resale_links WHERE id=v_link;
    RAISE EXCEPTION 'F3-04C history unexpectedly deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  -- Even after a linked hold is released, a fresh valid hold of the SAME
  -- physical unit must not create a second resale lineage for a new order.
  UPDATE public.recovery_reservations
    SET status='released',released_at=clock_timestamp()
    WHERE id=v_reservation;
  IF (SELECT review_reason FROM public.f304c_resale_link_reconciliation
    WHERE account_id=v_account AND link_id=v_link) <> 'reservation_not_held' THEN
    RAISE EXCEPTION 'F3-04C released historical link not flagged for review';
  END IF;
  INSERT INTO public.recovery_reservations(
    account_id,physical_unit_id,operation_key,status,requested_by,expires_at,reason
  ) VALUES(v_account,v_unit,'f304c-held-again','held',v_user,
    clock_timestamp()+INTERVAL '1 hour','synthetic repeat hold');
  BEGIN
    INSERT INTO public.recovery_resale_links(
      account_id,original_order_id,new_order_id,physical_unit_id,reservation_id,record_key
    ) SELECT v_account,v_original,v_third,v_unit,r.id,'f304c-unit-already-linked'
      FROM public.recovery_reservations r
      WHERE r.account_id=v_account AND r.operation_key='f304c-held-again';
    RAISE EXCEPTION 'F3-04C physical unit unexpectedly linked to another resale';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  IF (SELECT md5(string_agg(to_jsonb(o)::text,',' ORDER BY o.id))
      FROM public.order_confirmations o
      WHERE o.account_id=v_account AND o.id IN(v_original,v_new,v_third))
      IS DISTINCT FROM v_order_snapshot
    OR EXISTS(SELECT 1 FROM public.order_cancellations WHERE account_id=v_account AND order_id=v_original)
    OR EXISTS(SELECT 1 FROM public.order_payments WHERE account_id=v_account AND order_id=v_original)
    OR (SELECT count(*) FROM public.recovery_resale_links WHERE account_id=v_account) <> 1 THEN
    RAISE EXCEPTION 'F3-04C link changed existing business state or duplicated records';
  END IF;
  RAISE NOTICE 'F3_04C_SYNTHETIC_LINK_INTEGRITY_AND_NO_BUSINESS_EFFECTS_PASS';
END
$f304c_fixture$;

ROLLBACK;
DO $f304c_post$
BEGIN
  IF to_regclass('public.f304c_resale_link_reconciliation') IS NOT NULL OR
     to_regclass('public.recovery_resale_links') IS NOT NULL OR
     to_regclass('public.recovered_physical_units') IS NOT NULL OR
     to_regclass('public.recovery_reservations') IS NOT NULL THEN
    RAISE EXCEPTION 'F3-04C staged tables survived rollback';
  END IF;
END
$f304c_post$;
SELECT 'F3_04C_STAGED_LINK_ROLLBACK_PASS' AS result;
