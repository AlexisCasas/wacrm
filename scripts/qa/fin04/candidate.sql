-- FIN-04 isolated audit exclusion candidate. QA only; install after FIN-02/03.
BEGIN;

-- Includes legacy formal closures for read eligibility; does not backfill legacy data.
-- SECURITY INVOKER: board access remains subject to the underlying account RLS.
-- FIN-06 replaces this predicate with current closure generation.
CREATE FUNCTION public.fin04_is_closed(p_account uuid,p_order uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = '' AS $$
 SELECT EXISTS (SELECT 1 FROM public.order_admin_closures c WHERE c.account_id=p_account AND c.order_id=p_order)
$$;
ALTER FUNCTION public.fin04_is_closed(uuid,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin04_is_closed(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.fin04_is_closed(uuid,uuid) TO authenticated,service_role;

-- Only ordinary logistics conditions. Financial uncertainty and late cancellation are independent.
-- Document subjects are resolved through their current account-scoped association.
CREATE FUNCTION public.fin04_subject_excluded(p_account uuid,p_type text,p_kind text,p_subject uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = '' AS $$
 SELECT p_type IN ('AUD-01','AUD-02','AUD-03','AUD-04','AUD-05','AUD-06','AUD-07','AUD-08','AUD-09','AUD-10','AUD-13','AUD-14')
 AND public.fin04_is_closed(p_account,CASE WHEN p_kind='order' THEN p_subject
   WHEN p_kind='document' THEN (SELECT d.order_id FROM public.order_documents d WHERE d.account_id=p_account AND d.id=p_subject) END)
$$;
ALTER FUNCTION public.fin04_subject_excluded(uuid,text,text,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin04_subject_excluded(uuid,text,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.fin04_subject_excluded(uuid,text,text,uuid) TO authenticated,service_role;

-- Serialize creation/reopening with V2 closure using a dedicated, fail-fast lock.
-- No wait for an order lock while holding an incident row/cause lock.
CREATE FUNCTION public.fin04_guard_incident() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_order uuid;
BEGIN
 IF TG_OP='UPDATE' THEN
   IF OLD.status <> 'resolved' OR NEW.status='resolved' THEN RETURN NEW; END IF;
 END IF;
 IF NEW.type_code NOT IN ('AUD-01','AUD-02','AUD-03','AUD-04','AUD-05','AUD-06','AUD-07','AUD-08','AUD-09','AUD-10','AUD-13','AUD-14') THEN RETURN NEW; END IF;
 v_order:=CASE WHEN NEW.subject_kind='order' THEN NEW.subject_id ELSE
   (SELECT d.order_id FROM public.order_documents d WHERE d.account_id=NEW.account_id AND d.id=NEW.subject_id) END;
 IF v_order IS NOT NULL THEN
   IF NOT pg_try_advisory_xact_lock(hashtextextended('fin04_audit:'||v_order::text,0)) THEN
     RAISE EXCEPTION 'formal_close_concurrent_retry' USING ERRCODE='40001';
   END IF;
   IF public.fin04_is_closed(NEW.account_id,v_order) THEN RAISE EXCEPTION 'formal_order_closed' USING ERRCODE='55000'; END IF;
 END IF;
 RETURN NEW;
END;
$$;
ALTER FUNCTION public.fin04_guard_incident() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin04_guard_incident() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER logistics_incidents_fin04_closed BEFORE INSERT OR UPDATE OF status ON public.logistics_incidents
 FOR EACH ROW EXECUTE FUNCTION public.fin04_guard_incident();

-- Existing ordinary incidents are administratively resolved, not claimed as physically fixed.
-- Preserve the actual assignee if any; a previously unassigned incident receives an explicit SYSTEM
-- assignment, not a fabricated human assignment. Existing non-pickup case workflows are not closed.
CREATE FUNCTION public.fin04_on_close() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE i public.logistics_incidents%ROWTYPE; c public.order_admin_closures%ROWTYPE;
 v_system CONSTANT uuid:='00000000-0000-0000-0000-000000000000'; v_now timestamptz:=clock_timestamp();
BEGIN
 IF NOT pg_try_advisory_xact_lock(hashtextextended('fin04_audit:'||NEW.order_id::text,0)) THEN
   RAISE EXCEPTION 'formal_close_concurrent_retry' USING ERRCODE='40001';
 END IF;
 SELECT * INTO STRICT c FROM public.order_admin_closures x WHERE x.order_id=NEW.order_id AND x.account_id=NEW.account_id;
 FOR i IN SELECT x.* FROM public.logistics_incidents x
   WHERE x.account_id=NEW.account_id AND x.status<>'resolved'
     AND (x.order_id=NEW.order_id OR (x.subject_kind='document' AND EXISTS (
       SELECT 1 FROM public.order_documents d WHERE d.account_id=NEW.account_id AND d.id=x.subject_id AND d.order_id=NEW.order_id)))
     AND x.type_code IN ('AUD-01','AUD-02','AUD-03','AUD-04','AUD-05','AUD-06','AUD-07','AUD-08','AUD-09','AUD-10','AUD-13','AUD-14')
     AND NOT (x.type_code='AUD-10' AND EXISTS(SELECT 1 FROM public.non_pickup_cases z WHERE z.account_id=NEW.account_id AND z.order_id=NEW.order_id AND z.management_status<>'resolved'))
   ORDER BY x.id FOR UPDATE
 LOOP
   IF i.status='detected' THEN
     UPDATE public.logistics_incidents SET status='in_progress',assignee_user_id=v_system,assignee_name='system',
       started_at=v_now,updated_at=v_now,row_version=row_version+1 WHERE id=i.id RETURNING * INTO i;
     INSERT INTO public.logistics_incident_events(account_id,incident_id,version,event_type,from_status,to_status,actor_user_id,actor_name,actor_role,reason,detail)
       VALUES(NEW.account_id,i.id,i.row_version,'assigned','detected','in_progress',v_system,'system','system','pedido_finalizado',
       jsonb_build_object('source','formal_close','closed_by',c.closed_by,'request_key',NEW.request_key));
   END IF;
   UPDATE public.logistics_incidents SET status='resolved',resolution='pedido_finalizado',resolved_at=v_now,
     resolved_by=v_system,resolved_by_name='system',updated_at=v_now,row_version=row_version+1 WHERE id=i.id RETURNING * INTO i;
   INSERT INTO public.logistics_incident_events(account_id,incident_id,version,event_type,from_status,to_status,actor_user_id,actor_name,actor_role,reason,detail)
     VALUES(NEW.account_id,i.id,i.row_version,'resolved','in_progress','resolved',v_system,'system','system','pedido_finalizado',
       jsonb_build_object('source','formal_close','closed_by',c.closed_by,'request_key',NEW.request_key,'assignee_user_id',i.assignee_user_id));
   UPDATE public.logistics_incident_detections SET present=false,cleared_at=v_now
     WHERE account_id=NEW.account_id AND incident_id=i.id AND present;
 END LOOP;
 UPDATE public.shalom_no_pickup_detections SET cleared_at=v_now,cleared_reason='closed'
   WHERE account_id=NEW.account_id AND order_id=NEW.order_id AND cleared_at IS NULL;
 RETURN NEW;
END;
$$;
ALTER FUNCTION public.fin04_on_close() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin04_on_close() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER fin04_close_effects AFTER INSERT ON public.fin02_close_receipts FOR EACH ROW EXECUTE FUNCTION public.fin04_on_close();

-- Existing definitions with scoped eligibility changes only. Keep original ownership/ACL.
CREATE OR REPLACE FUNCTION public.logistics_detection_candidates(p_account UUID, p_type TEXT)
RETURNS TABLE (subject_kind TEXT, subject_id UUID, cause_key TEXT, fingerprint TEXT, subject_at TIMESTAMPTZ, evidence JSONB)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT k.* FROM (
  -- AUD-01: OCR finished, nothing associated it, still waiting for a person.
  SELECT 'document'::text, d.id, ''::text, ''::text, d.created_at,
         jsonb_build_array(jsonb_build_object('kind', 'order_document', 'ref_id', d.id))
    FROM public.order_documents d
   WHERE p_type = 'AUD-01' AND d.account_id = p_account AND d.kind = 'voucher' AND d.status = 'pending_review'
     AND d.association = 'pending' AND d.order_id IS NULL AND d.ocr_status = 'done'
     -- the same request that finishes the OCR associates afterwards: wait out the claim lifetime the application already uses (OCR_STALE_SECONDS)
     AND (d.ocr_claimed_at IS NULL OR d.ocr_claimed_at <= now() - interval '120 seconds')

  UNION ALL
  -- AUD-03: the last OCR attempt failed and the voucher has not been reviewed.
  SELECT 'document'::text, d.id, ''::text, d.ocr_attempts::text, d.created_at,
         jsonb_build_array(jsonb_build_object('kind', 'order_document', 'ref_id', d.id, 'note', 'ocr_error=' || COALESCE(d.ocr_error_code, 'unknown')))
    FROM public.order_documents d
   WHERE p_type = 'AUD-03' AND d.account_id = p_account AND d.kind = 'voucher' AND d.status = 'pending_review' AND d.ocr_status = 'failed'
     -- solved by another voucher: one of the same order was validated after this file was uploaded
     AND NOT EXISTS (SELECT 1 FROM public.order_documents v WHERE v.order_id = d.order_id AND v.account_id = p_account AND v.kind = 'voucher'
                        AND v.status = 'validated' AND v.validated_at >= d.created_at)
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = d.order_id)

  UNION ALL
  -- AUD-07 (a): the latest packaging dispatch of the order failed.
  SELECT 'order'::text, t.order_id, 'packaging'::text, t.id::text || ':' || t.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=packaging error=' || COALESCE(t.error_code, 'unknown')))
    FROM public.order_template_dispatches t
    JOIN public.order_confirmations o ON o.id = t.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND t.account_id = p_account AND t.status = 'failed'
     -- the latest ACTIVITY, not the latest row: an older dispatch can be retried after a newer one
     AND NOT EXISTS (SELECT 1 FROM public.order_template_dispatches n WHERE n.order_id = t.order_id AND n.account_id = p_account
                        AND (GREATEST(n.created_at, n.claimed_at, n.sending_at, n.finished_at, n.resolved_at), n.created_at, n.id)
                          > (GREATEST(t.created_at, t.claimed_at, t.sending_at, t.finished_at, t.resolved_at), t.created_at, t.id))
     AND NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.order_id = t.order_id AND l.status = 'ready_for_dispatch')
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = t.order_id)

  UNION ALL
  -- AUD-07 (b): the latest manual customer template of each kind failed.
  SELECT 'order'::text, t.order_id, 'customer:' || t.kind, t.id::text || ':' || t.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=customer_' || t.kind || ' error=' || COALESCE(t.error_code, 'unknown')))
    FROM public.order_customer_template_dispatches t
    JOIN public.order_confirmations o ON o.id = t.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND t.account_id = p_account AND t.status = 'failed'
     AND NOT EXISTS (SELECT 1 FROM public.order_customer_template_dispatches n WHERE n.account_id = p_account AND n.order_id = t.order_id AND n.kind = t.kind
                        AND (GREATEST(n.created_at, n.claimed_at, n.sending_at, n.finished_at, n.resolved_at), n.created_at, n.id)
                          > (GREATEST(t.created_at, t.claimed_at, t.sending_at, t.finished_at, t.resolved_at), t.created_at, t.id))
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = t.order_id)

  UNION ALL
  -- AUD-07 (c): the voucher notice of the CURRENT guide failed (it is only retried by a person).
  SELECT 'order'::text, m.order_id, 'shipment:voucher'::text, m.id::text || ':' || m.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=shipment_voucher error=' || COALESCE(m.error_code, 'unknown')))
    FROM public.order_shipment_voucher_messages m
    JOIN public.order_shipments s ON s.order_id = m.order_id AND s.account_id = p_account AND s.identifier_version = m.identifier_version
    JOIN public.order_confirmations o ON o.id = m.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND m.account_id = p_account AND m.status = 'failed' AND s.logistic_status IS DISTINCT FROM 'delivered'
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = m.order_id)

  UNION ALL
  -- AUD-07 (d): an automatic destination message of the CURRENT episode failed for good (no retry scheduled).
  SELECT 'order'::text, m.order_id, 'shipment:' || m.kind, m.id::text || ':' || m.attempt::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'template=' || m.kind || ' error=' || COALESCE(m.error_code, 'unknown')))
    FROM public.order_shipment_messages m
    JOIN public.order_shipments s ON s.order_id = m.order_id AND s.account_id = p_account AND s.destination_episode = m.destination_episode
    JOIN public.order_confirmations o ON o.id = m.order_id AND o.account_id = p_account
   WHERE p_type = 'AUD-07' AND m.account_id = p_account AND m.status = 'failed' AND m.next_attempt_at IS NULL AND s.logistic_status = 'at_destination'
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = m.order_id)

  UNION ALL
  -- AUD-08: exactly the state "Pedidos confirmados" shows as not found (single mapping, never re-implemented).
  SELECT 'order'::text, s.order_id, ''::text, s.identifier_version::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'shalom_error=' || COALESCE(s.last_error_code, 'unknown')))
    FROM public.order_shipments s
    JOIN public.order_confirmations o ON o.id = s.order_id AND o.account_id = p_account
    LEFT JOIN public.order_logistics l ON l.order_id = s.order_id
   WHERE p_type = 'AUD-08' AND s.account_id = p_account
     AND s.tracking_state = 'requires_attention'  -- implied by 'not_found' below; lets the (account_id, tracking_state) index narrow the read
     AND public.order_ui_status(l.status, s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) = 'not_found'
     AND NOT EXISTS (SELECT 1 FROM public.order_manual_deliveries x WHERE x.account_id = p_account AND x.order_id = s.order_id)
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = s.order_id)

  UNION ALL
  -- AUD-14: delivered (Shalom or by hand) and the CONFIRMED payments do not cover it. Only where the WACRM balance is trusted (balance_trusted_since).
  SELECT 'order'::text, o.id, ''::text, ''::text, o.confirmed_at,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'delivered financial_status=' || f.financial_status))
    FROM public.order_confirmations o
    JOIN public.order_financials f ON f.order_id = o.id AND f.account_id = p_account
    JOIN public.order_payment_settings ps ON ps.account_id = p_account AND ps.order_payments_enabled AND ps.balance_trusted_since IS NOT NULL
   WHERE p_type = 'AUD-14' AND o.account_id = p_account AND o.confirmed_at >= ps.balance_trusted_since
     AND f.financial_status IN ('unpaid', 'partially_paid')
     AND (EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.order_id = o.id AND s.account_id = p_account AND s.logistic_status = 'delivered')
          OR EXISTS (SELECT 1 FROM public.order_manual_deliveries x WHERE x.account_id = p_account AND x.order_id = o.id))
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = o.id)
  ) AS k(subject_kind,subject_id,cause_key,fingerprint,subject_at,evidence)
  WHERE NOT public.fin04_subject_excluded(p_account,p_type,k.subject_kind,k.subject_id)
$$;
CREATE OR REPLACE FUNCTION public.logistics_detection_unsettled(p_account UUID, p_type TEXT, p_subject UUID, p_cause TEXT, p_fingerprint TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT NOT public.fin04_subject_excluded(p_account,p_type,CASE WHEN p_type IN ('AUD-01','AUD-03') THEN 'document' ELSE 'order' END,p_subject)
    AND COALESCE(CASE
    -- reprocessing is not "associated or reviewed"
    WHEN p_type = 'AUD-01' THEN EXISTS (
      SELECT 1 FROM public.order_documents d WHERE d.id = p_subject AND d.account_id = p_account AND d.status = 'pending_review' AND d.association = 'pending')
    -- an OCR retry in flight; a later validated voucher or a cancellation does solve it
    WHEN p_type = 'AUD-03' THEN EXISTS (
      SELECT 1 FROM public.order_documents d
       WHERE d.id = p_subject AND d.account_id = p_account AND d.status = 'pending_review' AND d.ocr_status IN ('pending', 'failed')
         AND NOT EXISTS (SELECT 1 FROM public.order_documents v WHERE v.order_id = d.order_id AND v.account_id = p_account AND v.kind = 'voucher'
                            AND v.status = 'validated' AND v.validated_at >= d.created_at)
         AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = d.order_id))
    -- a manual refresh puts the shipment back to `active` and keeps the error: the same guide needs a good answer
    WHEN p_type = 'AUD-08' THEN EXISTS (
      SELECT 1 FROM public.order_shipments s
       WHERE s.account_id = p_account AND s.order_id = p_subject AND s.identifier_version::text = p_fingerprint
         AND s.tracking_state IN ('active', 'requires_attention') AND s.last_error_kind IS NOT NULL
         AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = s.order_id))
    -- a send that is claimed, sending, uncertain or waiting for its retry has not been sent
    WHEN p_type = 'AUD-07' THEN
      NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = p_subject)
      AND (
        (p_cause = 'packaging'
          AND NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.order_id = p_subject AND l.status = 'ready_for_dispatch')
          AND COALESCE((SELECT t.status FROM public.order_template_dispatches t WHERE t.order_id = p_subject AND t.account_id = p_account
                         ORDER BY GREATEST(t.created_at, t.claimed_at, t.sending_at, t.finished_at, t.resolved_at) DESC, t.created_at DESC, t.id DESC
                         LIMIT 1) <> 'sent', FALSE))
        OR (p_cause LIKE 'customer:%'
          AND COALESCE((SELECT t.status FROM public.order_customer_template_dispatches t
                         WHERE t.account_id = p_account AND t.order_id = p_subject AND t.kind = substr(p_cause, 10)
                         ORDER BY GREATEST(t.created_at, t.claimed_at, t.sending_at, t.finished_at, t.resolved_at) DESC, t.created_at DESC, t.id DESC
                         LIMIT 1) <> 'sent', FALSE))
        OR (p_cause = 'shipment:voucher' AND EXISTS (
          SELECT 1 FROM public.order_shipment_voucher_messages m
            JOIN public.order_shipments s ON s.order_id = m.order_id AND s.account_id = p_account AND s.identifier_version = m.identifier_version
           WHERE m.order_id = p_subject AND m.account_id = p_account AND m.status NOT IN ('sent', 'skipped') AND s.logistic_status IS DISTINCT FROM 'delivered'))
        OR (p_cause LIKE 'shipment:destination%' AND EXISTS (
          SELECT 1 FROM public.order_shipment_messages m
            JOIN public.order_shipments s ON s.order_id = m.order_id AND s.account_id = p_account AND s.destination_episode = m.destination_episode
           WHERE m.order_id = p_subject AND m.account_id = p_account AND m.kind = substr(p_cause, 10) AND m.status NOT IN ('sent', 'skipped')
             AND s.logistic_status = 'at_destination'))
      )
    ELSE FALSE
  END, FALSE)
$$;
CREATE OR REPLACE FUNCTION public.shalom_no_pickup_evaluate(p_account UUID, p_offset INTEGER, p_now TIMESTAMPTZ DEFAULT now())
RETURNS TABLE (
  order_id UUID, identifier_version INTEGER, guide_hash TEXT, guide_masked TEXT, arrival_id UUID, arrival_date DATE, entered_at TIMESTAMPTZ,
  entered_source TEXT, date_basis TEXT, destination_episode INTEGER, due_date DATE, outcome TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT s.order_id, s.identifier_version, g.hash, public.order_shipments_mask(s.tracking_number), a.id, a.arrival_date, a.entered_at,
         a.entered_source, a.date_basis, a.destination_episode, a.arrival_date + p_offset,
         CASE
           WHEN EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = s.order_id) THEN 'cancelled'
           WHEN s.logistic_status = 'delivered' OR s.tracking_state = 'delivered'
             OR EXISTS (SELECT 1 FROM public.order_manual_deliveries m WHERE m.account_id = p_account AND m.order_id = s.order_id) THEN 'picked_up'
           WHEN public.fin04_is_closed(p_account,s.order_id) OR s.tracking_state = 'stopped'
             OR EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.account_id = p_account AND f.order_id = s.order_id AND f.cleared_at IS NULL) THEN 'closed'
           WHEN s.identifier_version > 1 AND EXISTS (
                  SELECT 1 FROM public.order_shipment_events ev
                   WHERE ev.account_id = p_account AND ev.order_id = s.order_id AND ev.event_type = 'status_changed'
                     AND ev.to_status = 'at_destination' AND ev.identifier_version < s.identifier_version) THEN 'guide_change_ambiguous'
           WHEN s.logistic_status IS DISTINCT FROM 'at_destination' THEN 'not_at_destination'
           -- only a date Shalom gave in an unambiguous form can start the term
           WHEN a.date_basis IS NULL OR a.date_basis NOT IN ('zoned_timestamp', 'calendar_date', 'local_timestamp') THEN 'no_reliable_date'
           -- Shalom sometimes dates a delivery without flagging the order as delivered (pending confirmation with Shalom): not claimed either way.
           WHEN s.last_raw ->> 'entregado' = '[obj]' THEN 'delivery_ambiguous'
           WHEN s.tracking_state <> 'active' THEN 'tracking_attention'
           WHEN (p_now AT TIME ZONE 'America/Lima')::date < a.arrival_date + p_offset THEN 'not_due'
           -- "not picked up" needs a good answer from Shalom on or after the due day
           WHEN s.last_error_kind IS NOT NULL OR s.last_success_at IS NULL
             OR s.last_success_at < ((a.arrival_date + p_offset)::timestamp AT TIME ZONE 'America/Lima') THEN 'awaiting_confirmation'
           ELSE 'eligible'
         END
    FROM public.order_shipments s
    CROSS JOIN LATERAL (SELECT left(md5(s.tracking_number || '|' || s.tracking_code), 12) AS hash) g
    LEFT JOIN LATERAL (
      SELECT x.* FROM public.order_shipment_arrivals x
       WHERE x.account_id = p_account AND x.order_id = s.order_id AND x.guide_hash = g.hash
       ORDER BY x.identifier_version, x.destination_episode, x.created_at, x.id
       LIMIT 1
    ) a ON TRUE
   WHERE s.account_id = p_account AND p_offset = 16
$$;
CREATE OR REPLACE FUNCTION public.list_non_pickup_tracking(
  p_account UUID, p_actor UUID, p_filter TEXT, p_status TEXT DEFAULT NULL, p_assignee UUID DEFAULT NULL, p_carrier TEXT DEFAULT NULL,
  p_search TEXT DEFAULT NULL, p_arrived_from DATE DEFAULT NULL, p_arrived_to DATE DEFAULT NULL, p_after UUID DEFAULT NULL,
  p_limit INTEGER DEFAULT 25, p_now TIMESTAMPTZ DEFAULT now()
)
RETURNS TABLE (
  row_id UUID, order_id UUID, case_id UUID, row_version INTEGER, management_status TEXT, assigned_user_id UUID, assigned_name TEXT,
  carrier TEXT, customer_name TEXT, product TEXT, destination TEXT, guide_masked TEXT, arrival_date DATE, days_since_arrival INTEGER,
  age_bucket TEXT, situation TEXT
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
#variable_conflict use_column
DECLARE
  v_today DATE := (p_now AT TIME ZONE 'America/Lima')::date;
  v_search TEXT := NULLIF(btrim(p_search), '');
BEGIN
  PERFORM public.non_pickup_actor(p_account, p_actor);
  IF p_filter IS NULL OR p_filter NOT IN ('active', 'review_offer', 'abandonment_review', 'requires_review', 'resolved')
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
  WITH ev AS MATERIALIZED (
    SELECT e.order_id, e.guide_hash, e.guide_masked, e.arrival_date, e.date_basis, e.outcome
      FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) e
  ), from_cases AS (
    SELECT c.id AS row_id, c.order_id, c.id AS case_id, c.row_version, c.management_status, c.assigned_user_id, c.assigned_name,
           'shalom'::text AS carrier, c.guide_masked, c.arrival_date, (v_today - c.arrival_date) AS days_since_arrival,
           CASE WHEN v_today - c.arrival_date >= 30 THEN 'abandonment_review'
                WHEN v_today - c.arrival_date >= 20 THEN 'review_offer' ELSE 'not_due' END AS age_bucket,
           CASE WHEN ev.order_id IS NULL THEN 'tracking_unavailable'
                WHEN ev.guide_hash <> c.guide_hash THEN 'guide_changed' ELSE ev.outcome END AS situation
      FROM public.non_pickup_cases c
      LEFT JOIN ev ON ev.order_id = c.order_id
     WHERE c.account_id = p_account
  ), shalom_candidates AS (
    SELECT ev.order_id AS row_id, ev.order_id, NULL::uuid AS case_id, NULL::integer AS row_version, NULL::text AS management_status,
           NULL::uuid AS assigned_user_id, NULL::text AS assigned_name, 'shalom'::text AS carrier, ev.guide_masked,
           CASE WHEN ev.date_basis IN ('calendar_date', 'zoned_timestamp', 'local_timestamp') THEN ev.arrival_date END AS arrival_date,
           CASE WHEN ev.outcome IN ('eligible', 'not_due') AND ev.date_basis IN ('calendar_date', 'zoned_timestamp', 'local_timestamp')
                     AND ev.arrival_date <= v_today THEN v_today - ev.arrival_date END AS days_since_arrival,
           CASE
             WHEN ev.outcome IN ('picked_up', 'cancelled', 'closed', 'not_at_destination') THEN 'not_applicable'
             WHEN ev.outcome IN ('eligible', 'not_due') AND ev.date_basis IN ('calendar_date', 'zoned_timestamp', 'local_timestamp') AND ev.arrival_date <= v_today
               THEN CASE WHEN v_today - ev.arrival_date >= 30 THEN 'abandonment_review'
                         WHEN v_today - ev.arrival_date >= 20 THEN 'review_offer' ELSE 'not_due' END
             ELSE 'requires_review'
           END AS age_bucket,
           ev.outcome AS situation
      FROM ev
     WHERE NOT EXISTS (SELECT 1 FROM public.non_pickup_cases c
                        WHERE c.account_id = p_account AND c.order_id = ev.order_id
                          AND (c.guide_hash = ev.guide_hash OR c.management_status <> 'resolved'))
  ), manual_candidates AS (
    SELECT p.order_id AS row_id, p.order_id, NULL::uuid, NULL::integer, NULL::text, NULL::uuid, NULL::text, 'other'::text, NULL::text,
           NULL::date, NULL::integer, 'requires_review'::text, 'no_arrival_source'::text
      FROM public.order_manual_carrier_packaging p
      JOIN public.order_tracking_modes tm ON tm.account_id = p.account_id AND tm.order_id = p.order_id AND tm.tracking_mode = 'manual'
     WHERE p.account_id = p_account AND p.status = 'processed'
       AND NOT EXISTS (SELECT 1 FROM public.order_cancellations x WHERE x.account_id = p_account AND x.order_id = p.order_id)
       AND NOT EXISTS (SELECT 1 FROM public.order_manual_deliveries x WHERE x.account_id = p_account AND x.order_id = p.order_id)
       AND NOT EXISTS (SELECT 1 FROM public.order_finalizations x WHERE x.account_id = p_account AND x.order_id = p.order_id AND x.cleared_at IS NULL)
       AND NOT EXISTS (SELECT 1 FROM ev WHERE ev.order_id = p.order_id)
       AND NOT EXISTS (SELECT 1 FROM public.non_pickup_cases c WHERE c.account_id = p_account AND c.order_id = p.order_id)
  ), listed AS (
    SELECT * FROM from_cases
    UNION ALL SELECT * FROM shalom_candidates
    UNION ALL SELECT * FROM manual_candidates
  )
  SELECT r.row_id, r.order_id, r.case_id, r.row_version, r.management_status, r.assigned_user_id, r.assigned_name, r.carrier,
         o.customer_name::text, o.product::text, o.destination::text, r.guide_masked, r.arrival_date, r.days_since_arrival, r.age_bucket, r.situation
    FROM listed r
    JOIN public.order_confirmations o ON o.account_id = p_account AND o.id = r.order_id
   WHERE (r.case_id IS NOT NULL OR NOT public.fin04_is_closed(p_account,r.order_id))
     AND CASE p_filter
           WHEN 'resolved' THEN r.management_status IS NOT DISTINCT FROM 'resolved'
           WHEN 'active' THEN r.management_status IS DISTINCT FROM 'resolved'
                              AND (r.case_id IS NOT NULL OR r.age_bucket IN ('review_offer', 'abandonment_review'))
           ELSE r.management_status IS DISTINCT FROM 'resolved' AND r.age_bucket = p_filter
         END
     AND (p_status IS NULL OR r.management_status = p_status OR (p_status = 'none' AND r.case_id IS NULL))
     AND (p_assignee IS NULL OR r.assigned_user_id = p_assignee)
     AND (p_carrier IS NULL OR r.carrier = p_carrier)
     AND (v_search IS NULL OR strpos(lower(o.customer_name), lower(v_search)) > 0 OR strpos(lower(o.destination), lower(v_search)) > 0)
     AND (p_arrived_from IS NULL OR r.arrival_date >= p_arrived_from)
     AND (p_arrived_to IS NULL OR r.arrival_date <= p_arrived_to)
     AND (p_after IS NULL OR r.row_id < p_after)
   ORDER BY r.row_id DESC
   LIMIT p_limit + 1;
END;
$$;
CREATE OR REPLACE FUNCTION public.open_non_pickup_case(p_account UUID, p_actor UUID, p_order UUID, p_reason TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_actor RECORD;
  v_eval RECORD;
  v_existing public.non_pickup_cases%ROWTYPE;
  v_case UUID;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_today DATE := (now() AT TIME ZONE 'America/Lima')::date;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_order IS NULL OR v_reason IS NULL OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_actor FROM public.non_pickup_actor(p_account, p_actor);
  PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_open:' || p_account::text || ':' || p_order::text, 0));

  IF public.fin04_is_closed(p_account,p_order) THEN RETURN jsonb_build_object('ok',false,'reason','not_eligible'); END IF;
  SELECT e.guide_hash, e.guide_masked, e.arrival_date, e.date_basis, e.outcome INTO v_eval
    FROM public.shalom_no_pickup_evaluate(p_account, 16, now()) e WHERE e.order_id = p_order LIMIT 1;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_eligible'); END IF;

  -- The same guide is the same episode, including an already resolved one.
  SELECT * INTO v_existing FROM public.non_pickup_cases
   WHERE account_id = p_account AND order_id = p_order AND guide_hash = v_eval.guide_hash;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'case_id', v_existing.id, 'row_version', v_existing.row_version);
  END IF;
  IF v_eval.outcome <> 'eligible' OR v_eval.date_basis NOT IN ('calendar_date', 'zoned_timestamp', 'local_timestamp')
     OR v_eval.arrival_date IS NULL OR v_today - v_eval.arrival_date < 20 THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_eligible');
  END IF;
  IF EXISTS (SELECT 1 FROM public.non_pickup_cases
              WHERE account_id = p_account AND order_id = p_order AND management_status <> 'resolved') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'older_open_episode');
  END IF;

  INSERT INTO public.non_pickup_cases (account_id, order_id, guide_hash, guide_masked, arrival_date, arrival_basis)
  VALUES (p_account, p_order, v_eval.guide_hash, v_eval.guide_masked, v_eval.arrival_date, v_eval.date_basis)
  RETURNING id INTO v_case;
  INSERT INTO public.non_pickup_case_events
    (account_id, case_id, order_id, version, action, from_status, to_status, actor_user_id, actor_name, actor_area, reason)
  VALUES (p_account, v_case, p_order, 1, 'opened', NULL, 'in_review', p_actor, v_actor.actor_name, v_actor.actor_area, v_reason);
  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE, 'case_id', v_case, 'row_version', 1);
END;
$$;
CREATE OR REPLACE FUNCTION public.logistics_policy_order_out(p_account UUID, p_order UUID, p_payments BOOLEAN DEFAULT FALSE)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = p_order)
     OR EXISTS (SELECT 1 FROM public.confirmed_order_list_exclusions e WHERE e.account_id = p_account AND e.order_id = p_order) THEN
    RETURN TRUE;
  END IF;
  IF p_payments THEN
    RETURN FALSE;
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_deliveries m WHERE m.account_id = p_account AND m.order_id = p_order)
     OR EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.account_id = p_account AND f.order_id = p_order AND f.cleared_at IS NULL)
     OR EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = p_order AND s.logistic_status = 'delivered') THEN
    RETURN TRUE;
  END IF;
  IF public.fin04_is_closed(p_account,p_order) THEN RETURN TRUE; END IF;
  RETURN FALSE;
END; $$;
CREATE OR REPLACE FUNCTION public.logistics_history_findings(p_account UUID, p_now TIMESTAMPTZ DEFAULT now())
RETURNS TABLE (
  type_code TEXT, subject_kind TEXT, subject_id UUID, cause_key TEXT, fingerprint TEXT, order_id UUID, subject_at TIMESTAMPTZ,
  classification TEXT, reason_code TEXT, incorporable BOOLEAN, problem_at TIMESTAMPTZ, problem_at_source TEXT, evidence JSONB
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
-- findings:begin
WITH cancelled AS (
  SELECT c.order_id FROM public.order_cancellations c WHERE c.account_id = p_account
),
delivered AS (
  SELECT s.order_id, s.status_changed_at AS at, 'shalom_delivered'::text AS source
    FROM public.order_shipments s WHERE s.account_id = p_account AND s.logistic_status = 'delivered'
  UNION ALL
  SELECT m.order_id, m.delivered_at, 'manual_delivery'
    FROM public.order_manual_deliveries m WHERE m.account_id = p_account
),
-- the approved engine rules, with the SAME definitions the live detector uses
engine AS (
  SELECT r.code AS type_code, k.subject_kind, k.subject_id, k.cause_key, k.fingerprint, k.subject_at, k.evidence
    FROM unnest(ARRAY['AUD-01', 'AUD-03', 'AUD-07', 'AUD-08']) AS r(code)
    CROSS JOIN LATERAL public.logistics_detection_candidates(p_account, r.code) k
   -- a switched-off source says nothing
   WHERE (r.code <> 'AUD-08' OR EXISTS (SELECT 1 FROM public.order_shipment_settings x WHERE x.account_id = p_account AND x.shalom_tracking_enabled))
),
engine_findings AS (
  SELECT e.type_code, e.subject_kind, e.subject_id, e.cause_key, e.fingerprint,
         CASE WHEN e.subject_kind = 'order' THEN e.subject_id
              ELSE (SELECT d.order_id FROM public.order_documents d WHERE d.id = e.subject_id AND d.account_id = p_account) END AS order_id,
         e.subject_at,
         'confirmed_pending'::text AS classification,
         CASE e.type_code
           WHEN 'AUD-01' THEN 'voucher_without_order'
           WHEN 'AUD-03' THEN 'voucher_ocr_failed'
           WHEN 'AUD-07' THEN 'customer_message_failed'
           WHEN 'AUD-08' THEN 'guide_not_found_in_shalom'
           ELSE 'delivered_balance_not_recorded' END AS reason_code,
         TRUE AS incorporable,
         CASE e.type_code
           WHEN 'AUD-01' THEN e.subject_at
           WHEN 'AUD-03' THEN (SELECT d.updated_at FROM public.order_documents d WHERE d.id = e.subject_id AND d.account_id = p_account)
           WHEN 'AUD-07' THEN COALESCE(
             (SELECT COALESCE(t.finished_at, t.created_at) FROM public.order_template_dispatches t
               WHERE t.account_id = p_account AND t.id::text = split_part(e.fingerprint, ':', 1)),
             (SELECT COALESCE(t.finished_at, t.created_at) FROM public.order_customer_template_dispatches t
               WHERE t.account_id = p_account AND t.id::text = split_part(e.fingerprint, ':', 1)),
             (SELECT COALESCE(t.finished_at, t.created_at) FROM public.order_shipment_voucher_messages t
               WHERE t.account_id = p_account AND t.id::text = split_part(e.fingerprint, ':', 1)),
             (SELECT COALESCE(t.finished_at, t.created_at) FROM public.order_shipment_messages t
               WHERE t.account_id = p_account AND t.id::text = split_part(e.fingerprint, ':', 1)))
           WHEN 'AUD-08' THEN (SELECT s.first_failure_at FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = e.subject_id LIMIT 1)
           ELSE (SELECT min(d.at) FROM delivered d WHERE d.order_id = e.subject_id) END AS problem_at,
         CASE e.type_code
           WHEN 'AUD-01' THEN 'voucher_uploaded'
           WHEN 'AUD-03' THEN 'last_ocr_attempt'
           WHEN 'AUD-07' THEN 'failed_send'
           WHEN 'AUD-08' THEN 'first_failed_query'
           ELSE 'delivery' END AS problem_at_source,
         e.evidence
    FROM engine e
),
-- AUD-10, the approved no-pickup rule (16 days), with its own evaluator
no_pickup AS (
  SELECT 'AUD-10'::text, 'order'::text, n.order_id, 'shalom_guide:' || n.guide_hash, n.guide_hash, n.order_id, n.entered_at,
         CASE n.outcome WHEN 'eligible' THEN 'confirmed_pending' WHEN 'no_reliable_date' THEN 'insufficient' ELSE 'investigate' END,
         'no_pickup_' || n.outcome,
         n.outcome <> 'no_reliable_date',
         CASE WHEN n.due_date IS NOT NULL THEN n.due_date::timestamp AT TIME ZONE 'America/Lima' END,
         CASE WHEN n.due_date IS NOT NULL THEN 'pickup_due_date' END,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note',
           'guide=' || n.guide_masked || ' arrival=' || COALESCE(n.arrival_date::text, 'unknown') || ' outcome=' || n.outcome))
    FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) n
   WHERE n.outcome IN ('eligible', 'awaiting_confirmation', 'delivery_ambiguous', 'tracking_attention', 'no_reliable_date', 'guide_change_ambiguous')
     -- doubtful states only matter once the term has passed
     AND (n.due_date IS NULL OR n.due_date <= (p_now AT TIME ZONE 'America/Lima')::date)
     AND EXISTS (SELECT 1 FROM public.order_shipments s
                  WHERE s.account_id = p_account AND s.order_id = n.order_id AND s.logistic_status = 'at_destination')
),
-- delivered with a balance, but from before the date the account trusts its balances
untrusted_balance AS (
  SELECT 'AUD-14'::text, 'order'::text, o.id, ''::text, ''::text, o.id, o.confirmed_at, 'insufficient'::text,
         'balance_not_trusted_for_that_date'::text, FALSE,
         (SELECT min(d.at) FROM delivered d WHERE d.order_id = o.id), 'delivery'::text, '[]'::jsonb
    FROM public.order_confirmations o
    LEFT JOIN public.order_payment_settings ps ON ps.account_id = p_account AND ps.order_payments_enabled
    LEFT JOIN public.order_financials f ON f.order_id = o.id AND f.account_id = p_account
   WHERE o.account_id = p_account AND EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = o.id)
     AND (ps.balance_trusted_since IS NULL OR o.confirmed_at < ps.balance_trusted_since)
     AND COALESCE(f.financial_status, 'unpaid') IN ('unpaid', 'partially_paid')
     AND o.id NOT IN (SELECT order_id FROM cancelled)
),
-- ---------------- indicators: criteria NOT approved, report only ----------------
voucher_without_shipment AS (
  SELECT 'NEW-01'::text, 'order'::text, l.order_id, ''::text, ''::text, l.order_id, o.confirmed_at, 'investigate'::text,
         'validated_voucher_without_tracking'::text, FALSE, l.validated_at, 'voucher_validated'::text, '[]'::jsonb
    FROM public.order_logistics l
    JOIN public.order_confirmations o ON o.id = l.order_id AND o.account_id = p_account
   WHERE l.account_id = p_account AND l.voucher_document_id IS NOT NULL AND l.validated_at < p_now - interval '24 hours'
     AND NOT EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = l.order_id)
     AND NOT EXISTS (SELECT 1 FROM public.order_manual_carrier_documents m WHERE m.account_id = p_account AND m.order_id = l.order_id)
     AND NOT EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = l.order_id)
     AND l.order_id NOT IN (SELECT order_id FROM cancelled)
),
no_progress AS (
  SELECT 'AUD-05'::text, 'order'::text, o.id, ''::text, ''::text, o.id, o.confirmed_at, 'insufficient'::text,
         'no_logistics_record_after_7_days'::text, FALSE, o.confirmed_at, 'order_confirmed'::text, '[]'::jsonb
    FROM public.order_confirmations o
   WHERE o.account_id = p_account AND o.confirmed_at < p_now - interval '7 days'
     AND NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM public.order_documents d WHERE d.account_id = p_account AND d.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM public.order_manual_carrier_documents m WHERE m.account_id = p_account AND m.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = o.id)
     AND o.id NOT IN (SELECT order_id FROM cancelled)
),
not_packed AS (
  SELECT 'AUD-06'::text, 'order'::text, l.order_id, ''::text, ''::text, l.order_id, o.confirmed_at, 'investigate'::text,
         'validated_voucher_not_packed_after_48_hours'::text, FALSE, l.validated_at, 'voucher_validated'::text, '[]'::jsonb
    FROM public.order_logistics l
    JOIN public.order_confirmations o ON o.id = l.order_id AND o.account_id = p_account
   WHERE l.account_id = p_account AND l.status = 'voucher_validated' AND l.packaging_mode IS DISTINCT FROM 'voucher_direct'
     AND l.validated_at < p_now - interval '48 hours'
     AND NOT EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = l.order_id)
     AND l.order_id NOT IN (SELECT order_id FROM cancelled)
),
stale_tracking AS (
  SELECT 'AUD-09'::text, 'order'::text, s.order_id, ''::text, ''::text, s.order_id, o.confirmed_at, 'investigate'::text,
         'tracking_without_good_answer_for_72_hours'::text, FALSE, COALESCE(s.last_success_at, s.created_at), 'last_good_answer'::text, '[]'::jsonb
    FROM public.order_shipments s
    JOIN public.order_confirmations o ON o.id = s.order_id AND o.account_id = p_account
   WHERE s.account_id = p_account AND s.tracking_state = 'active' AND s.suspended_at IS NULL AND s.logistic_status IS DISTINCT FROM 'delivered'
     AND COALESCE(s.last_success_at, s.created_at) < p_now - interval '72 hours'
     AND s.order_id NOT IN (SELECT order_id FROM cancelled)
),
live_guides AS (
  SELECT s.order_id, s.tracking_number, s.tracking_code, s.created_at
    FROM public.order_shipments s
   WHERE s.account_id = p_account AND s.tracking_state <> 'stopped' AND s.tracking_number IS NOT NULL AND s.order_id NOT IN (SELECT order_id FROM cancelled)
     AND NOT public.fin04_is_closed(p_account,s.order_id)
),
shared_guide AS (
  SELECT 'AUD-13'::text, 'order'::text, g.order_id, ''::text, ''::text, g.order_id, o.confirmed_at, 'investigate'::text,
         'same_guide_on_several_orders'::text, FALSE, g.created_at, 'guide_registered'::text, '[]'::jsonb
    FROM live_guides g
    JOIN (SELECT tracking_number, tracking_code FROM live_guides GROUP BY 1, 2 HAVING count(DISTINCT order_id) > 1) dup
      ON dup.tracking_number = g.tracking_number AND dup.tracking_code IS NOT DISTINCT FROM g.tracking_code
    JOIN public.order_confirmations o ON o.id = g.order_id AND o.account_id = p_account
),
confirmed_sums AS (
  SELECT p.order_id, sum(p.amount) AS amount FROM public.order_payments p WHERE p.account_id = p_account AND p.status = 'confirmed' GROUP BY 1
),
balance_mismatch AS (
  SELECT 'NEW-02'::text, 'order'::text, o.id, ''::text, ''::text, o.id, o.confirmed_at, 'investigate'::text,
         'recorded_balance_differs_from_confirmed_payments'::text, FALSE, f.updated_at, 'balance_updated'::text, '[]'::jsonb
    FROM public.order_confirmations o
    LEFT JOIN public.order_financials f ON f.order_id = o.id AND f.account_id = p_account
    LEFT JOIN confirmed_sums c ON c.order_id = o.id
   WHERE o.account_id = p_account AND COALESCE(f.paid_confirmed, 0) <> COALESCE(c.amount, 0)
),
refund_open AS (
  SELECT 'NEW-03'::text, 'order'::text, c.order_id, ''::text, ''::text, c.order_id, o.confirmed_at, 'investigate'::text,
         'cancelled_with_refund_not_recorded'::text, FALSE, c.cancelled_at, 'cancellation'::text, '[]'::jsonb
    FROM public.order_cancellations c
    JOIN public.order_confirmations o ON o.id = c.order_id AND o.account_id = p_account
   WHERE c.account_id = p_account AND c.refund_required
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellation_refunds r
                      WHERE r.account_id = p_account AND r.order_id = c.order_id
                        AND NOT EXISTS (SELECT 1 FROM public.order_cancellation_refund_voids v WHERE v.refund_id = r.id))
),
cancelled_delivered AS (
  SELECT 'NEW-04'::text, 'order'::text, o.id, ''::text, ''::text, o.id, o.confirmed_at, 'investigate'::text,
         'cancelled_and_delivered'::text, FALSE, (SELECT min(d.at) FROM delivered d WHERE d.order_id = o.id), 'delivery'::text, '[]'::jsonb
    FROM public.order_confirmations o
   WHERE o.account_id = p_account AND o.id IN (SELECT order_id FROM cancelled) AND EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = o.id)
),
-- ---------------- solved: it failed once and there is evidence it was corrected ----------------
message_recovered AS (
  SELECT 'AUD-07'::text, 'order'::text, e.order_id, 'solved:destination_message'::text, ''::text, e.order_id, o.confirmed_at, 'resolved'::text,
         'failed_message_sent_later'::text, FALSE, min(e.created_at), 'first_failed_send'::text, '[]'::jsonb
    FROM public.order_shipment_events e
    JOIN public.order_confirmations o ON o.id = e.order_id AND o.account_id = p_account
   WHERE e.account_id = p_account AND e.event_type = 'destination_customer_message_failed'
     AND EXISTS (SELECT 1 FROM public.order_shipment_events s
                  WHERE s.account_id = p_account AND s.order_id = e.order_id AND s.event_type = 'destination_customer_message_sent' AND s.created_at > e.created_at)
     AND NOT EXISTS (SELECT 1 FROM engine x WHERE x.type_code = 'AUD-07' AND x.subject_id = e.order_id)
   GROUP BY e.order_id, o.confirmed_at
),
-- the notice never arrived, but the order was delivered afterwards: there is nothing left to do
message_moot AS (
  SELECT 'AUD-07'::text, 'order'::text, e.order_id, 'solved:delivered_anyway'::text, ''::text, e.order_id, o.confirmed_at, 'resolved'::text,
         'failed_message_but_delivered'::text, FALSE, min(e.created_at), 'first_failed_send'::text, '[]'::jsonb
    FROM public.order_shipment_events e
    JOIN public.order_confirmations o ON o.id = e.order_id AND o.account_id = p_account
   WHERE e.account_id = p_account AND e.event_type = 'destination_customer_message_failed'
     AND EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = e.order_id)
     AND NOT EXISTS (SELECT 1 FROM public.order_shipment_events s
                      WHERE s.account_id = p_account AND s.order_id = e.order_id AND s.event_type = 'destination_customer_message_sent' AND s.created_at > e.created_at)
     AND NOT EXISTS (SELECT 1 FROM engine x WHERE x.type_code = 'AUD-07' AND x.subject_id = e.order_id)
   GROUP BY e.order_id, o.confirmed_at
),
guide_recovered AS (
  SELECT 'AUD-08'::text, 'order'::text, e.order_id, 'solved:tracking'::text, ''::text, e.order_id, o.confirmed_at, 'resolved'::text,
         'tracking_answered_later'::text, FALSE, min(e.created_at), 'first_attention'::text, '[]'::jsonb
    FROM public.order_shipment_events e
    JOIN public.order_confirmations o ON o.id = e.order_id AND o.account_id = p_account
    JOIN public.order_shipments s ON s.order_id = e.order_id AND s.account_id = p_account
   WHERE e.account_id = p_account AND e.event_type = 'requires_attention'
     AND s.last_error_kind IS NULL AND s.last_success_at > e.created_at AND s.tracking_state IN ('active', 'delivered')
   GROUP BY e.order_id, o.confirmed_at
)
SELECT f.* FROM (
SELECT * FROM engine_findings
UNION ALL SELECT * FROM no_pickup
UNION ALL SELECT * FROM voucher_without_shipment
UNION ALL SELECT * FROM no_progress
UNION ALL SELECT * FROM not_packed
UNION ALL SELECT * FROM stale_tracking
UNION ALL SELECT * FROM shared_guide
UNION ALL SELECT * FROM balance_mismatch
UNION ALL SELECT * FROM refund_open
UNION ALL SELECT * FROM cancelled_delivered
UNION ALL SELECT * FROM message_recovered
UNION ALL SELECT * FROM message_moot
UNION ALL SELECT * FROM guide_recovered
) f
WHERE f.classification = 'resolved' OR f.type_code IN ('NEW-02','NEW-03','NEW-04')
   OR NOT public.fin04_is_closed(p_account,f.order_id)
-- findings:end
$$;
CREATE OR REPLACE VIEW public.logistics_incident_board
WITH (security_invoker = true) AS
SELECT i.id, i.account_id, i.type_code, i.subject_kind, i.subject_id, i.cause_key, i.order_id, i.document_id, i.cause, i.priority, i.status,
       i.assignee_user_id, i.assignee_name, i.detected_at, i.updated_at, i.row_version, i.reopen_count,
       CASE WHEN h.origin = 'historical' THEN 'historical' ELSE 'new' END AS origin,
       COALESCE(h.problem_at, i.detected_at) AS problem_at,
       h.problem_at IS NOT NULL AS problem_at_known,
       CASE
         WHEN i.status = 'resolved' AND x.incident_id IS NOT NULL THEN 'dismissed'
         WHEN i.status = 'resolved' THEN 'resolved'
         WHEN i.status = 'in_progress' THEN 'in_progress'
         WHEN i.reopen_count > 0 THEN 'reopened'
         WHEN h.classification = 'investigate' THEN 'investigating'
         ELSE 'pending' END AS work_state,
       -- FALSE: the data no longer shows the problem. Nobody is assumed to have solved it: a person verifies and closes.
       d.present AS condition_present
  FROM public.logistics_incidents i
  LEFT JOIN public.logistics_history_incidents h ON h.incident_id = i.id
  LEFT JOIN public.logistics_incident_dispositions x ON x.incident_id = i.id AND x.version = i.row_version
  LEFT JOIN public.logistics_incident_detections d
    ON d.account_id = i.account_id AND d.type_code = i.type_code AND d.subject_kind = i.subject_kind AND d.subject_id = i.subject_id
   AND d.cause_key = i.cause_key AND d.incident_id = i.id
 WHERE i.type_code <> 'AUD-14'
   AND (i.status = 'resolved' OR NOT public.fin04_subject_excluded(i.account_id,i.type_code,i.subject_kind,i.subject_id)
        OR (i.type_code='AUD-10' AND EXISTS (SELECT 1 FROM public.non_pickup_cases c WHERE c.account_id=i.account_id AND c.order_id=i.order_id AND c.management_status <> 'resolved')));


COMMIT;
