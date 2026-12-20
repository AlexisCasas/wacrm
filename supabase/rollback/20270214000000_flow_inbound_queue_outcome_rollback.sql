-- Refuses while a message is still waiting or held for review. Tombstones of handled messages are dropped.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.flow_inbound_queue WHERE state <> 'done') THEN RAISE EXCEPTION 'flow_inbound_queue still holds unhandled messages'; END IF;
END $$;
DELETE FROM public.flow_inbound_queue WHERE state = 'done';
ALTER TABLE public.flow_inbound_queue DROP CONSTRAINT IF EXISTS flow_inbound_queue_stage_check;
ALTER TABLE public.flow_inbound_queue DROP CONSTRAINT IF EXISTS flow_inbound_queue_state_check;
ALTER TABLE public.flow_inbound_queue ADD CONSTRAINT flow_inbound_queue_state_check CHECK (state IN ('pending', 'review'));
ALTER TABLE public.flow_inbound_queue DROP COLUMN downstream, DROP COLUMN stage, DROP COLUMN stage_started, DROP COLUMN review_reason, DROP COLUMN done_at;
