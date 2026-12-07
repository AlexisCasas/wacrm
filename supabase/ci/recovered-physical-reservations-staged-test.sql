-- F3-04B draft model: syntax, account FK, unique held lock, deny by default.
-- Must leave baseline DB unchanged: synthetic transaction and ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/recovered_physical_reservations_DRAFT.sql
DO $$
DECLARE t TEXT; v_role TEXT; v_op TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['recovered_physical_units','recovery_reservations'] LOOP
    IF to_regclass('public.'||t) IS NULL THEN
      RAISE EXCEPTION 'F3-04B missing draft table: %', t;
    END IF;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid=to_regclass('public.'||t)) THEN
      RAISE EXCEPTION 'F3-04B missing RLS: %', t;
    END IF;
    IF EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename=t) THEN
      RAISE EXCEPTION 'F3-04B draft unexpectedly enabled browser policy: %', t;
    END IF;
    FOREACH v_role IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
      FOREACH v_op IN ARRAY ARRAY['SELECT','INSERT','UPDATE','DELETE'] LOOP
        IF has_table_privilege(v_role,'public.'||t,v_op) THEN
          RAISE EXCEPTION 'F3-04B draft unexpectedly permits % for % on %',v_op,v_role,t;
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
  IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conname='f304b_unit_candidate' AND contype='f') OR
     NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conname='f304b_reservation_unit' AND contype='f') THEN
    RAISE EXCEPTION 'F3-04B missing account-scoped foreign key';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_index idx JOIN pg_class tab ON idx.indrelid=tab.oid
      JOIN pg_class ix ON idx.indexrelid=ix.oid
    WHERE tab.oid='public.recovery_reservations'::regclass
      AND ix.relname='f304b_one_held_reservation_per_unit'
      AND idx.indisunique AND idx.indisvalid AND idx.indpred IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'F3-04B missing exclusive held-reservation index';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger
      WHERE tgrelid='public.recovery_reservations'::regclass
        AND tgname='f304b_reservation_transition_guard' AND NOT tgisinternal) THEN
    RAISE EXCEPTION 'F3-04B missing transition guard';
  END IF;
  IF to_regprocedure('public.create_recovery_reservation(uuid,uuid,uuid,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'F3-04B unexpected live reservation RPC';
  END IF;
END;
$$;
-- Synthetic lifecycle and invariants: NEVER a production reservation.
DO $f304b$
DECLARE
  v_actor UUID := gen_random_uuid();
  v_account UUID;
  v_contact UUID := gen_random_uuid();
  v_conv UUID := gen_random_uuid();
  v_order UUID := gen_random_uuid();
  v_other_order UUID := gen_random_uuid();
  v_candidate UUID := gen_random_uuid();
  v_unit UUID := gen_random_uuid();
  v_held UUID := gen_random_uuid();
  v_now TIMESTAMPTZ := clock_timestamp();
BEGIN
  INSERT INTO auth.users(id,email) VALUES(v_actor,'f304b-physical@example.invalid');
  SELECT account_id INTO v_account FROM public.profiles WHERE user_id=v_actor;
  IF v_account IS NULL THEN RAISE EXCEPTION 'F3-04B missing account fixture'; END IF;
  INSERT INTO public.contacts(id,user_id,account_id,phone,name)
    VALUES(v_contact,v_actor,v_account,'51901777044','F304B synthetic');
  INSERT INTO public.conversations(id,user_id,account_id,contact_id)
    VALUES(v_conv,v_actor,v_account,v_contact);
  INSERT INTO public.order_confirmations
    (id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
     seller_name,confirmed_by_name,request_key,delivery_status)
    VALUES
    (v_order,v_account,v_conv,'F304B synthetic','900000044','Synthetic item',1,10,
     'Lima','Synthetic seller','Synthetic seller','F304B-order-1','held'),
    (v_other_order,v_account,v_conv,'F304B other','900000045','Synthetic item',1,10,
     'Lima','Synthetic seller','Synthetic seller','F304B-order-2','held');
  INSERT INTO public.recovery_candidates(
    id,account_id,order_id,shipment_id,identifier_version,destination_episode,
    guide_hash,guide_masked,reason,location,rules_version,evidence,blockers,
    status,identified_by,identified_by_name,identified_by_role,identified_at
  ) VALUES(
    v_candidate,v_account,v_order,gen_random_uuid(),1,1,
    repeat('a',64),'***44','no_pickup','at_destination',1,'{}'::jsonb,
    ARRAY['business_rules_pending']::text[],'identified',v_actor,'Synthetic','logistics',v_now
  );
  -- A valid candidate must not be usable for a different original order.
  BEGIN
    INSERT INTO public.recovered_physical_units(
      account_id,original_candidate_id,original_order_id,external_unit_key,
      physically_verified_quantity,custody_status
    ) VALUES(v_account,v_candidate,v_other_order,'bad-order-unit',1,'unverified');
    RAISE EXCEPTION 'F3-04B mismatched order unexpectedly accepted';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
  -- A location claim without physical receipt reference must fail.
  BEGIN
    INSERT INTO public.recovered_physical_units(
      account_id,original_candidate_id,original_order_id,external_unit_key,
      physically_verified_quantity,custody_status
    ) VALUES(v_account,v_candidate,v_order,'missing-receipt-unit',1,'at_warehouse');
    RAISE EXCEPTION 'F3-04B custody without receipt unexpectedly accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  INSERT INTO public.recovered_physical_units(
    id,account_id,original_candidate_id,original_order_id,external_unit_key,
    physically_verified_quantity,custody_status,receipt_reference
  ) VALUES(v_unit,v_account,v_candidate,v_order,'verified-unit-001',
    1,'at_warehouse',gen_random_uuid());
  -- Writes here use disposable superuser directly to prove DDL;
  -- there is no service-role privilege nor any live reservation API.
  INSERT INTO public.recovery_reservations(
    id,account_id,physical_unit_id,operation_key,status,requested_by,
    requested_at,expires_at,reason
  ) VALUES(v_held,v_account,v_unit,'hold-first-0001','held',v_actor,
    v_now,v_now + INTERVAL '1 hour','synthetic reservation check');
  BEGIN
    INSERT INTO public.recovery_reservations(
      account_id,physical_unit_id,operation_key,status,requested_by,
      requested_at,expires_at,reason
    ) VALUES(v_account,v_unit,'hold-second-0002','held',v_actor,
      v_now,v_now + INTERVAL '1 hour','second synthetic hold');
    RAISE EXCEPTION 'F3-04B double active reservation unexpectedly accepted';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  UPDATE public.recovery_reservations
    SET status='released',released_at=clock_timestamp()
    WHERE id=v_held;
  INSERT INTO public.recovery_reservations(
    account_id,physical_unit_id,operation_key,status,requested_by,
    requested_at,expires_at,reason
  ) VALUES(v_account,v_unit,'hold-second-0002','held',v_actor,
    v_now,v_now + INTERVAL '1 hour','second synthetic hold');
  -- Historical rows cannot be reopened, changed, deleted, or expired early.
  BEGIN
    UPDATE public.recovery_reservations
      SET status='held',released_at=NULL WHERE id=v_held;
    RAISE EXCEPTION 'F3-04B released reservation unexpectedly reopened';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    UPDATE public.recovery_reservations
      SET operation_key='rewritten-00001' WHERE id=v_held;
    RAISE EXCEPTION 'F3-04B reservation identity unexpectedly changed';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    DELETE FROM public.recovery_reservations WHERE id=v_held;
    RAISE EXCEPTION 'F3-04B reservation history unexpectedly deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    UPDATE public.recovery_reservations
      SET status='expired',released_at=clock_timestamp()
      WHERE account_id=v_account AND operation_key='hold-second-0002';
    RAISE EXCEPTION 'F3-04B active reservation expired before deadline';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  BEGIN
    INSERT INTO public.recovery_reservations(
      account_id,physical_unit_id,operation_key,status,requested_by,
      requested_at,expires_at,reason
    ) VALUES(v_account,v_unit,'hold-first-0001','proposed',v_actor,
      v_now,NULL,'retry after release');
    RAISE EXCEPTION 'F3-04B reused operation key unexpectedly accepted';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  IF (SELECT count(*) FROM public.recovery_reservations
      WHERE account_id=v_account AND physical_unit_id=v_unit AND status='held') <> 1 THEN
    RAISE EXCEPTION 'F3-04B invalid held reservation count';
  END IF;
  RAISE NOTICE 'F3_04B_SYNTHETIC_EXCLUSIVE_RESERVATION_AND_RELEASE_PASS';
END
$f304b$;

ROLLBACK;
DO $$
BEGIN
  IF to_regclass('public.recovered_physical_units') IS NOT NULL OR
     to_regclass('public.recovery_reservations') IS NOT NULL OR
     EXISTS(SELECT 1 FROM pg_indexes WHERE schemaname='public'
       AND indexname='f304b_candidate_account_draft') THEN
    RAISE EXCEPTION 'F3-04B draft schema survived rollback';
  END IF;
END;
$$;
SELECT 'F3_04B_STAGED_RESERVATION_MODEL_ROLLBACK_PASS' AS result;
