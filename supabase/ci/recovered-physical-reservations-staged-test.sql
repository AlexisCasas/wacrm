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
  IF to_regprocedure('public.create_recovery_reservation(uuid,uuid,uuid,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'F3-04B unexpected live reservation RPC';
  END IF;
END;
$$;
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
