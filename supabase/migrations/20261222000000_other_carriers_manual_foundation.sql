-- WACRM | Other carriers manual tracking | FOUNDATION ONLY (inert until application routes are added).
-- No Shalom table, shipment poller, voucher, packaging, payments, UI state or existing RPC is altered.
-- ABSENCE of a configuration row means 'shalom'. This default is deliberately fail-safe.
-- Do not apply to production without separate approval, QA and a recorded rollback.
BEGIN;

CREATE TABLE IF NOT EXISTS public.order_tracking_modes (
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id uuid NOT NULL,
  tracking_mode text NOT NULL DEFAULT 'shalom',
  manual_agency_name text,
  configured_by uuid NOT NULL,
  configured_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, order_id),
  CONSTRAINT order_tracking_modes_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT order_tracking_modes_mode_check CHECK (tracking_mode IN ('shalom', 'manual')),
  CONSTRAINT order_tracking_modes_agency_check CHECK (
    (tracking_mode = 'shalom' AND manual_agency_name IS NULL) OR
    (tracking_mode = 'manual' AND manual_agency_name IS NOT NULL
      AND btrim(manual_agency_name) <> '' AND char_length(manual_agency_name) <= 120
      AND manual_agency_name !~ '[[:cntrl:]]')
  )
);
COMMENT ON TABLE public.order_tracking_modes IS
  'Optional per-order manual carrier selection. Missing row is Shalom; manual mode is NOT a logistics status. Foundation has no runtime effect until gated readers/writers ship.';

CREATE TABLE IF NOT EXISTS public.order_tracking_mode_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  actor_user_id uuid NOT NULL,
  previous_mode text NOT NULL,
  new_mode text NOT NULL,
  previous_agency_name text,
  new_agency_name text,
  changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT order_tracking_mode_events_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT order_tracking_mode_events_mode_check CHECK (
    previous_mode IN ('shalom', 'manual') AND new_mode IN ('shalom', 'manual')
  )
);
CREATE INDEX IF NOT EXISTS order_tracking_mode_events_order_idx
  ON public.order_tracking_mode_events (account_id, order_id, changed_at DESC);

ALTER TABLE public.order_tracking_modes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_tracking_mode_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_tracking_modes FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.order_tracking_mode_events FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.order_tracking_modes TO authenticated, service_role;
GRANT SELECT ON public.order_tracking_mode_events TO authenticated, service_role;
GRANT INSERT, UPDATE, DELETE ON public.order_tracking_modes TO service_role;
GRANT INSERT ON public.order_tracking_mode_events TO service_role;

DROP POLICY IF EXISTS order_tracking_modes_read ON public.order_tracking_modes;
CREATE POLICY order_tracking_modes_read ON public.order_tracking_modes
  FOR SELECT USING (public.order_logistics_access(account_id));
DROP POLICY IF EXISTS order_tracking_mode_events_read ON public.order_tracking_mode_events;
CREATE POLICY order_tracking_mode_events_read ON public.order_tracking_mode_events
  FOR SELECT USING (public.order_logistics_access(account_id));

-- Called only by a server-side service-role route. The server must derive account/actor from the session.
-- The existing logistics actor helper rechecks area, account-role and feature flag in the database.
CREATE OR REPLACE FUNCTION public.configure_order_tracking_mode(
  p_account uuid, p_actor uuid, p_order uuid, p_mode text, p_manual_agency_name text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_name text;
  v_status text;
  v_started timestamptz;
  v_old_mode text;
  v_old_agency text;
  v_agency text := NULLIF(btrim(p_manual_agency_name), '');
BEGIN
  v_actor_name := public.order_logistics_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  IF p_mode IS NULL OR p_mode NOT IN ('shalom', 'manual') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_mode');
  END IF;
  IF p_mode = 'manual' AND (v_agency IS NULL OR char_length(v_agency) > 120 OR v_agency ~ '[[:cntrl:]]') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_agency');
  END IF;
  IF p_mode = 'shalom' AND p_manual_agency_name IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'agency_not_allowed_for_shalom');
  END IF;

  PERFORM public.order_logistics_lock(p_order);
  SELECT l.status, l.packaging_started_at INTO v_status, v_started
    FROM public.order_logistics l
   WHERE l.order_id = p_order AND l.account_id = p_account FOR UPDATE;
  IF v_started IS NOT NULL OR v_status IN ('packing', 'ready_for_dispatch') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'packaging_already_started');
  END IF;
  -- Never switch a tracking mode over an already registered Shalom shipment.
  IF EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.order_id = p_order AND s.account_id = p_account) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'shipment_already_registered');
  END IF;

  SELECT tracking_mode, manual_agency_name INTO v_old_mode, v_old_agency
    FROM public.order_tracking_modes
   WHERE account_id = p_account AND order_id = p_order FOR UPDATE;
  v_old_mode := COALESCE(v_old_mode, 'shalom');
  -- Avoid a nested CASE/THEN inside PL/pgSQL's IF condition:
  -- compare the normalized agency directly without changing semantics.
  IF v_old_mode = p_mode AND (
    (p_mode = 'manual' AND v_old_agency IS NOT DISTINCT FROM v_agency)
    OR (p_mode = 'shalom' AND v_old_agency IS NULL)
  ) THEN
    RETURN jsonb_build_object('ok', true, 'changed', false, 'tracking_mode', v_old_mode);
  END IF;

  INSERT INTO public.order_tracking_modes (account_id, order_id, tracking_mode, manual_agency_name, configured_by)
  VALUES (p_account, p_order, p_mode, CASE WHEN p_mode = 'manual' THEN v_agency ELSE NULL END, p_actor)
  ON CONFLICT (account_id, order_id) DO UPDATE
    SET tracking_mode = EXCLUDED.tracking_mode,
        manual_agency_name = EXCLUDED.manual_agency_name,
        configured_by = EXCLUDED.configured_by,
        configured_at = now();

  INSERT INTO public.order_tracking_mode_events
    (account_id, order_id, actor_user_id, previous_mode, new_mode, previous_agency_name, new_agency_name)
  VALUES (p_account, p_order, p_actor, v_old_mode, p_mode, v_old_agency,
          CASE WHEN p_mode = 'manual' THEN v_agency ELSE NULL END);
  RETURN jsonb_build_object('ok', true, 'changed', true, 'tracking_mode', p_mode);
END;
$$;
ALTER FUNCTION public.configure_order_tracking_mode(uuid, uuid, uuid, text, text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.configure_order_tracking_mode(uuid, uuid, uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.configure_order_tracking_mode(uuid, uuid, uuid, text, text)
  TO service_role;

COMMIT;
