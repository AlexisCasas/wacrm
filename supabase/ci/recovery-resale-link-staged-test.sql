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
      'f304c_idempotent') AND contype='u') <> 3
    THEN RAISE EXCEPTION 'F3-04C missing exclusive linkage'; END IF;
  IF NOT EXISTS(SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.recovery_resale_links'::regclass
      AND tgname='f304c_resale_link_immutable' AND NOT tgisinternal)
    THEN RAISE EXCEPTION 'F3-04C missing immutable trigger'; END IF;
  IF to_regprocedure('public.create_recovery_resale(uuid,uuid,uuid)') IS NOT NULL
    THEN RAISE EXCEPTION 'F3-04C unexpected live resale function'; END IF;
  RAISE NOTICE 'F3_04C_ACCOUNT_ORDER_RESERVATION_INTEGRITY_PASS';
END
$f304c$;
ROLLBACK;
DO $f304c_post$
BEGIN
  IF to_regclass('public.recovery_resale_links') IS NOT NULL OR
     to_regclass('public.recovered_physical_units') IS NOT NULL OR
     to_regclass('public.recovery_reservations') IS NOT NULL THEN
    RAISE EXCEPTION 'F3-04C staged tables survived rollback';
  END IF;
END
$f304c_post$;
SELECT 'F3_04C_STAGED_LINK_ROLLBACK_PASS' AS result;
