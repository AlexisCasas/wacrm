-- One expressly approved historical order, never a bulk apply. Owner/service operator only.
-- H1/H2 must be installed. Before APPLY, independently verify global customer sending OFF.
\set ON_ERROR_STOP on
\if :apply
BEGIN TRANSACTION ISOLATION LEVEL SERIALIZABLE;
\else
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
\endif
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '2s';
SELECT set_config('wacrm.h3.account', :'account', true) AS a,
       set_config('wacrm.h3.actor', :'actor', true) AS b,
       set_config('wacrm.h3.order', :'order_id', true) AS c,
       set_config('wacrm.h3.document', :'document_id', true) AS d,
       set_config('wacrm.h3.apply', :'apply', true) AS e \gset
DO $$
DECLARE
 a uuid := current_setting('wacrm.h3.account')::uuid;
 u uuid := current_setting('wacrm.h3.actor')::uuid;
 o uuid := current_setting('wacrm.h3.order')::uuid;
 d uuid := current_setting('wacrm.h3.document')::uuid;
 do_apply boolean := current_setting('wacrm.h3.apply')::boolean;
 predecessor uuid;
 r jsonb;
 item jsonb;
BEGIN
 -- Match the RPC's UUID pagination and reject a stale or mislinked approved document.
 IF NOT EXISTS (SELECT 1 FROM public.order_logistics l JOIN public.order_documents v ON v.id=l.voucher_document_id AND v.account_id=l.account_id AND v.order_id=l.order_id
 WHERE l.account_id=a AND l.order_id=o AND v.id=d AND v.kind='voucher' AND v.status='validated') THEN
   RAISE EXCEPTION 'H3 approved voucher is not the current validated voucher';
 END IF;
 SELECT l.order_id INTO predecessor FROM public.order_logistics l
 JOIN public.order_confirmations q ON q.id=l.order_id AND q.account_id=l.account_id
 WHERE l.account_id=a AND l.voucher_document_id IS NOT NULL AND l.order_id<o ORDER BY l.order_id DESC LIMIT 1;
 r := public.reconcile_shalom_voucher_shipments(a,u,false,1,predecessor);
 item := r->'items'->0;
 IF r->>'ok' IS DISTINCT FROM 'true' OR r->>'processed' IS DISTINCT FROM '1'
   OR item->>'order_id' IS DISTINCT FROM o::text OR item->>'document_id' IS DISTINCT FROM d::text
   OR COALESCE((item->>'before_list_cutoff')::boolean,false) THEN
   RAISE EXCEPTION 'H3 pilot target or visibility check failed';
 END IF;
 IF item->>'outcome' IS DISTINCT FROM 'eligible_register' THEN
   RAISE EXCEPTION 'H3 pilot is not eligible for new registration: %',item->>'outcome';
 END IF;
 -- Only a new registration is allowed. Any other result aborts the entire transaction.
 IF do_apply THEN
   IF to_regclass('public.shalom_provider_circuit') IS NULL THEN RAISE EXCEPTION 'H2 circuit absent'; END IF;
   r := public.reconcile_shalom_voucher_shipments(a,u,true,1,predecessor);
   item := r->'items'->0;
   IF r->>'ok' IS DISTINCT FROM 'true' OR r->>'processed' IS DISTINCT FROM '1'
     OR item->>'order_id' IS DISTINCT FROM o::text OR item->>'document_id' IS DISTINCT FROM d::text
     OR item->>'outcome' IS DISTINCT FROM 'registered'
     OR COALESCE((item->>'before_list_cutoff')::boolean,false) THEN
     RAISE EXCEPTION 'H3 pilot apply mismatch; transaction rolled back';
   END IF;
 END IF;
 RAISE NOTICE 'H3_PILOT=PASS (apply=%, exactly one approved order, no provider call)',do_apply;
END $$;
\if :apply
COMMIT;
\else
ROLLBACK;
\endif
