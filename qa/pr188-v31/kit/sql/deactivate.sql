\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '10s';
SELECT set_config('wacrm.account_id', :'account_id', true);

DO $rollback$
DECLARE
  v_account  uuid := current_setting('wacrm.account_id')::uuid;
  v_expected constant timestamptz := TIMESTAMPTZ '2026-11-29 05:00:00+00';
  v_current  timestamptz;
  v_rows     integer;
BEGIN
  SELECT confirmed_orders_visible_from INTO v_current
  FROM public.order_integration_settings
  WHERE account_id = v_account
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'ABORT: la cuenta no tiene fila de configuracion';
  END IF;
  IF v_current IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'ABORT: valor actual inesperado: %', v_current;
  END IF;

  SELECT count(*) INTO v_rows
  FROM public.order_integration_settings
  WHERE confirmed_orders_visible_from IS NOT NULL;
  IF v_rows <> 1 THEN
    RAISE EXCEPTION 'ABORT: se esperaba 1 cuenta con corte, hay %', v_rows;
  END IF;

  UPDATE public.order_integration_settings
  SET confirmed_orders_visible_from = NULL
  WHERE account_id = v_account
    AND confirmed_orders_visible_from = v_expected;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 1 THEN
    RAISE EXCEPTION 'ABORT: se esperaba 1 fila afectada, fueron %', v_rows;
  END IF;
END
$rollback$;

COMMIT;
