-- FLOW-LANES-03: the one role that cannot be told from what a flow records. A marked flow keeps going when the seller writes.
-- Additive; only read for accounts with follow-up lanes. Nothing is marked by this migration.
CREATE TABLE IF NOT EXISTS public.flow_followup_roles (
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  flow_id uuid NOT NULL REFERENCES public.flows(id) ON DELETE CASCADE,
  role text NOT NULL CHECK (role IN ('payment_reminder')),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, flow_id)
);
ALTER TABLE public.flow_followup_roles ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.flow_followup_roles FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.flow_followup_roles TO service_role;
