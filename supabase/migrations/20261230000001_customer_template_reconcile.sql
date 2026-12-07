-- ============================================================
-- 20261230000001_customer_template_reconcile   (SHALOM-FIX-01)
--
-- One bounded, idempotent reconciliation of the summary / voucher sends that WhatsApp accepted but WACRM could not record.
-- CREATING IT RUNS NOTHING. It sends no message and writes no logistics state: it records the fact through the SAME official RPCs the app
-- uses (finish_ / resolve_order_customer_template); "Procesado" is then derived by the existing read models.
--
-- Evidence required for 'confirmed_sent' (everything else is left exactly as it is, for review):
--   exactly ONE outbound template message of the same conversation, template and sender, saved between 5 s before and 2 min after the
--   dispatch was marked 'sending', with a WhatsApp id, status sent / delivered / read, not linked to nor claimable by another dispatch.
--
-- SECURITY INVOKER and EXECUTE only for service_role: the function adds no privilege to anybody.
-- p_apply = FALSE (default) is a pure preview.
-- ============================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.reconcile_order_customer_templates(
  p_account UUID, p_since TIMESTAMPTZ, p_until TIMESTAMPTZ, p_apply BOOLEAN DEFAULT FALSE
) RETURNS TABLE (
  dispatch_id UUID, order_id UUID, kind TEXT, previous_status TEXT, classification TEXT, evidence_message_id UUID, applied BOOLEAN, detail TEXT
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
  r RECORD;
  v_result JSONB;
BEGIN
  IF p_account IS NULL OR p_since IS NULL OR p_until IS NULL OR p_until <= p_since THEN
    RAISE EXCEPTION 'invalid_window' USING ERRCODE = '22023';
  END IF;

  FOR r IN
    WITH d AS (
      SELECT x.* FROM public.order_customer_template_dispatches x
       WHERE x.account_id = p_account AND x.status IN ('claimed', 'sending', 'uncertain')
         AND x.created_at >= p_since AND x.created_at < p_until
    ), c AS (
      SELECT d.id AS did, m.id AS mid
        FROM d JOIN public.messages m
          ON m.conversation_id = d.conversation_id AND m.template_name = d.template_name AND m.content_type = 'template'
         AND m.sender_type = 'agent' AND m.sender_id = d.actor_user_id
         AND m.created_at >= d.sending_at - interval '5 seconds' AND m.created_at < d.sending_at + interval '2 minutes'
       WHERE NOT EXISTS (SELECT 1 FROM public.order_customer_template_dispatches o WHERE o.message_row_id = m.id)
    ), shared AS (
      SELECT c.mid FROM c GROUP BY c.mid HAVING count(*) > 1
    ), a AS (
      SELECT c.did, count(*) AS n, min(c.mid::text)::uuid AS mid, bool_or(c.mid IN (SELECT s.mid FROM shared s)) AS is_shared
        FROM c GROUP BY c.did
    )
    SELECT d.id, d.order_id, d.kind, d.status, d.actor_user_id, d.voucher_document_id, d.sending_at, d.finished_at, d.error_code,
           m.id AS mid, m.message_id AS wamid,
           CASE
             WHEN d.status <> 'uncertain' AND COALESCE(d.sending_at, d.claimed_at) > now() - interval '10 minutes' THEN 'in_flight'
             WHEN EXISTS (SELECT 1 FROM public.order_tracking_modes t WHERE t.account_id = d.account_id AND t.order_id = d.order_id AND t.tracking_mode <> 'shalom') THEN 'other_agency'
             WHEN EXISTS (SELECT 1 FROM public.order_cancellations k WHERE k.account_id = d.account_id AND k.order_id = d.order_id) THEN 'cancelled_order'
             WHEN d.sending_at IS NULL THEN 'never_sent'
             WHEN a.n IS NULL THEN 'no_evidence'
             WHEN a.n > 1 OR a.is_shared THEN 'ambiguous'
             WHEN m.status = 'failed' THEN 'delivery_failed'
             WHEN m.message_id IS NULL OR m.status NOT IN ('sent', 'delivered', 'read') THEN 'no_evidence'
             ELSE 'confirmed_sent'
           END AS class
      FROM d
      LEFT JOIN a ON a.did = d.id
      LEFT JOIN public.messages m ON m.id = a.mid AND a.n = 1
     ORDER BY d.created_at, d.id
  LOOP
    dispatch_id := r.id; order_id := r.order_id; kind := r.kind; previous_status := r.status;
    classification := r.class; evidence_message_id := r.mid; applied := FALSE; detail := NULL;

    IF p_apply AND r.class = 'confirmed_sent' THEN
      BEGIN
        IF r.status = 'uncertain' THEN
          v_result := public.resolve_order_customer_template(p_account, r.actor_user_id, r.id, 'confirmed_sent');
        ELSE
          v_result := public.finish_order_customer_template(p_account, r.actor_user_id, r.id, 'sent', r.mid, r.wamid, NULL);
        END IF;
        IF v_result->>'ok' IS DISTINCT FROM 'true' THEN
          detail := 'refused:' || COALESCE(v_result->>'reason', 'unknown');
        ELSE
          -- resolve() does not carry the evidence: complete it, only on the row just resolved.
          UPDATE public.order_customer_template_dispatches x
             SET message_row_id = r.mid, wamid = r.wamid
           WHERE x.id = r.id AND x.account_id = p_account AND x.message_row_id IS NULL;
          INSERT INTO public.order_logistics_events (account_id, order_id, document_id, event_type, outcome, actor_user_id, actor_name, detail)
          VALUES (p_account, r.order_id, r.voucher_document_id, 'template_resolved', 'ok', r.actor_user_id, 'SHALOM-FIX-01 conciliación',
                  jsonb_build_object('source', 'shalom_fix01_reconcile', 'customer_dispatch_id', r.id, 'kind', r.kind, 'message_row_id', r.mid,
                                     'previous_status', r.status, 'previous_finished_at', r.finished_at, 'previous_error_code', r.error_code, 'sending_at', r.sending_at));
          applied := TRUE;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        applied := FALSE; detail := 'error:' || SQLSTATE;
      END;
    END IF;
    RETURN NEXT;
  END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_order_customer_templates(UUID, TIMESTAMPTZ, TIMESTAMPTZ, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_order_customer_templates(UUID, TIMESTAMPTZ, TIMESTAMPTZ, BOOLEAN) TO service_role;
COMMIT;
