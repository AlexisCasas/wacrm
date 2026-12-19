-- FLOW-LANES-03: a customer message that would send while another pass is sending to the same contact waits here, in arrival order.
-- Rows are deleted as soon as they are handled. Additive; without the table the engine behaves as before.
CREATE TABLE IF NOT EXISTS public.flow_inbound_queue (
  seq bigint GENERATED ALWAYS AS IDENTITY,
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  contact_id uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  message_wamid text NOT NULL,
  input jsonb NOT NULL,
  answers_run_id uuid,
  answers_node_key text,
  -- It will serve a destination flow: until it is handled (and recorded as used) it is not a reply to the product either.
  serves_destination boolean NOT NULL DEFAULT false,
  attempts integer NOT NULL DEFAULT 0,
  state text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'review')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, message_wamid)
);
CREATE INDEX IF NOT EXISTS idx_flow_inbound_queue_pending ON public.flow_inbound_queue (account_id, contact_id, seq) WHERE state = 'pending';
ALTER TABLE public.flow_inbound_queue ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.flow_inbound_queue FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.flow_inbound_queue TO service_role;
