-- FLOW-QUEUE-02: a queued message remembers which stage it is in (flows, then automations, then AI) so that a message no flow used
-- continues to the later stages once, and a crash never repeats a stage whose outcome is unknown. Additive.
SET lock_timeout = '5s';

ALTER TABLE public.flow_inbound_queue
  ADD COLUMN IF NOT EXISTS downstream jsonb,
  ADD COLUMN IF NOT EXISTS stage text NOT NULL DEFAULT 'flows',
  ADD COLUMN IF NOT EXISTS stage_started boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS review_reason text,
  ADD COLUMN IF NOT EXISTS done_at timestamptz;
ALTER TABLE public.flow_inbound_queue DROP CONSTRAINT IF EXISTS flow_inbound_queue_stage_check;
ALTER TABLE public.flow_inbound_queue ADD CONSTRAINT flow_inbound_queue_stage_check CHECK (stage IN ('flows', 'automations', 'ai'));
-- 'done' rows are tombstones (no message content): a redelivery of the same message finds them and is not handled again.
ALTER TABLE public.flow_inbound_queue DROP CONSTRAINT IF EXISTS flow_inbound_queue_state_check;
ALTER TABLE public.flow_inbound_queue ADD CONSTRAINT flow_inbound_queue_state_check CHECK (state IN ('pending', 'review', 'done'));
