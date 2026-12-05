-- F3-NR-02 · DESIGN CANDIDATE ONLY. NOT A MIGRATION; NEVER APPLY DIRECTLY.
-- Kept outside supabase/migrations and with no live caller/flag/worker.
-- New, isolated model only. Existing Shalom, Olva, order, voucher,
-- payment, shipment and inbox tables are not touched.
--
-- SECURITY DESIGN: no direct writes from authenticated/anon; eventual
-- server-side RPC must validate session-derived account, operator area,
-- same-account evidence, expected row_version and request_key atomically.
-- No financial, resale, stock or WhatsApp actions are implemented here.
--
-- IMPORTANT: this is a DRAFT schema for review and isolated QA, not a
-- claim of tested production-safe migrations or a release authorization.
CREATE TABLE public.non_pickup_case_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.non_pickup_cases (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id UUID NOT NULL,
  identifier_version INTEGER NOT NULL,
  destination_episode INTEGER NOT NULL,
  arrival_date DATE NOT NULL,
  arrival_basis TEXT NOT NULL,
  management_status TEXT NOT NULL DEFAULT 'in_review',
  assigned_user_id UUID,
  row_version INTEGER NOT NULL DEFAULT 1,
  opened_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  resolved_at TIMESTAMPTZ,
  CONSTRAINT non_pickup_cases_account_id_id UNIQUE (id, account_id),
  CONSTRAINT non_pickup_cases_episode UNIQUE (account_id, order_id, identifier_version, destination_episode),
  CONSTRAINT non_pickup_cases_guide_version CHECK (identifier_version >= 1 AND destination_episode >= 1),
  CONSTRAINT non_pickup_cases_arrival_basis CHECK (arrival_basis IN ('calendar_date', 'zoned_timestamp')),
  CONSTRAINT non_pickup_cases_status CHECK (management_status IN ('in_review', 'offered', 'referred', 'in_return', 'returned', 'resolved')),
  CONSTRAINT non_pickup_cases_version CHECK (row_version >= 1),
  CONSTRAINT non_pickup_cases_resolved_at CHECK ((management_status = 'resolved') = (resolved_at IS NOT NULL))
);
-- Never silently reopen a resolved episode by inserting a second active case.
CREATE UNIQUE INDEX non_pickup_cases_one_open_order
  ON public.non_pickup_cases(account_id, order_id)
  WHERE management_status <> 'resolved';
CREATE INDEX non_pickup_cases_queue
  ON public.non_pickup_cases(account_id, management_status, arrival_date DESC, id DESC);

CREATE TABLE public.non_pickup_case_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  case_id UUID NOT NULL,
  version INTEGER NOT NULL,
  action TEXT NOT NULL,
  from_status TEXT,
  to_status TEXT NOT NULL,
  actor_user_id UUID NOT NULL,
  actor_area TEXT NOT NULL,
  reason TEXT NOT NULL,
  physical_receipt_id UUID,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT non_pickup_case_events_case FOREIGN KEY (case_id, account_id)
    REFERENCES public.non_pickup_cases(id, account_id),
  CONSTRAINT non_pickup_case_events_version UNIQUE (case_id, version),
  CONSTRAINT non_pickup_case_events_version_positive CHECK (version >= 1),
  CONSTRAINT non_pickup_case_events_action CHECK (action IN ('opened', 'mark_offered', 'refer', 'start_return', 'confirm_return', 'resolve', 'reopen')),
  CONSTRAINT non_pickup_case_events_roles CHECK (actor_area IN ('logistics', 'supervisor', 'system')),
  CONSTRAINT non_pickup_case_events_reason CHECK (char_length(btrim(reason)) BETWEEN 1 AND 500),
  CONSTRAINT non_pickup_case_events_receipt CHECK ((action = 'confirm_return') = (physical_receipt_id IS NOT NULL))
);
CREATE INDEX non_pickup_case_events_history
  ON public.non_pickup_case_events(account_id, case_id, version DESC);

CREATE TABLE public.non_pickup_case_requests (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  request_key TEXT NOT NULL,
  case_id UUID NOT NULL,
  action TEXT NOT NULL,
  actor_user_id UUID NOT NULL,
  expected_version INTEGER NOT NULL,
  payload_hash TEXT NOT NULL,
  result_version INTEGER NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY(account_id, request_key),
  CONSTRAINT non_pickup_case_requests_case FOREIGN KEY (case_id, account_id)
    REFERENCES public.non_pickup_cases(id, account_id),
  CONSTRAINT non_pickup_case_requests_request_key CHECK (char_length(request_key) BETWEEN 8 AND 100),
  CONSTRAINT non_pickup_case_requests_versions CHECK (expected_version >= 1 AND result_version >= expected_version),
  CONSTRAINT non_pickup_case_requests_hash CHECK (payload_hash ~ '^[a-f0-9]{64}$')
);

-- Structural deny-by-default; no SELECT/INSERT/UPDATE/DELETE policies exist.
-- Write RPCs and authenticated SELECT policies come ONLY in a separately
-- reviewed increment after QA of real account / role / evidence constraints.
ALTER TABLE public.non_pickup_case_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_cases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_case_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.non_pickup_case_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.non_pickup_case_settings, public.non_pickup_cases,
  public.non_pickup_case_events, public.non_pickup_case_requests
  FROM PUBLIC, anon, authenticated;
