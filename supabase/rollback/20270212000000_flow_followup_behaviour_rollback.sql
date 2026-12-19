-- Only with every account switched off (the mode guard of 20270209000000 already forbids 'off' with active follow-ups).
BEGIN;
SET lock_timeout = '5s';
LOCK TABLE public.account_flow_followup_settings IN ACCESS EXCLUSIVE MODE;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.account_flow_followup_settings WHERE mode <> 'off') THEN RAISE EXCEPTION 'followup_still_enabled'; END IF;
END $$;
DROP FUNCTION IF EXISTS public.flow_followup_promote(uuid, uuid, uuid);
DROP TABLE IF EXISTS public.flow_inbound_uses;
ALTER TABLE public.account_flow_followup_settings DROP COLUMN IF EXISTS product_field_id, DROP COLUMN IF EXISTS destination_field_id;
COMMIT;
