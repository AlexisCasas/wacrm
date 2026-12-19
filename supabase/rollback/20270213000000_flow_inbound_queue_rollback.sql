-- Refuses while any message is still waiting or held for review: dropping it would lose the message's turn.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.flow_inbound_queue) THEN RAISE EXCEPTION 'flow_inbound_queue is not empty'; END IF;
END $$;
DROP TABLE public.flow_inbound_queue;
