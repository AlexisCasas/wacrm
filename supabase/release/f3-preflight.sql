-- Phase 3 preflight. READ ONLY: run before applying, STOP on any error. It writes nothing and copies nothing.
-- The rollback restores seven functions to the text in this repository; if the database holds other text, that rollback would be wrong.
\set ON_ERROR_STOP on
BEGIN READ ONLY;
DO $$
DECLARE bad TEXT;
BEGIN
  SELECT string_agg(e.name, ', ') INTO bad
    FROM (VALUES
  ('mark_order_delivered_manual', 'a7aaace38ce9ccf92dad7a3d5b6642e4'),
  ('begin_template_dispatch', 'b60cd94d7c1d3c1ce1a950fd6c527aba'),
  ('mark_template_dispatch_sending', '1f30d55bafedeff53b556e348d79422b'),
  ('review_order_document', 'a85917b7e3487cd3d99c4a0935505dcf'),
  ('finish_template_dispatch', '6385b237195e0569251e3ad9b73ea094'),
  ('resolve_template_dispatch', 'e7b9c6789f3ad4b9aa38abb5ea5b0333'),
  ('associate_order_document', 'b612a909c264367fe90bf20d25267b8e')
    ) e(name, body_md5)
   WHERE (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.proname = e.name) <> 1
      OR (SELECT md5(p.prosrc) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.proname = e.name) <> e.body_md5;
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'F3_PREFLIGHT=STOP functions differ from the repository: %', bad; END IF;
  IF to_regclass('public.logistics_incidents') IS NOT NULL THEN RAISE EXCEPTION 'F3_PREFLIGHT=STOP Phase 3 objects already exist'; END IF;
  IF EXISTS (SELECT 1 FROM public.notifications WHERE type NOT IN ('conversation_assigned', 'shipment_destination_alert')) THEN
    RAISE EXCEPTION 'F3_PREFLIGHT=STOP unknown notification types';
  END IF;
END $$;
SELECT 'F3_PREFLIGHT=PASS';
COMMIT;
