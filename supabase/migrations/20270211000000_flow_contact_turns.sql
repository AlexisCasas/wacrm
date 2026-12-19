-- FLOW-TURN-01: who is walking a contact's Flow right now, visible to every application process.
-- A leased row per (account, contact). Additive; the engine behaves as before when these functions do not exist.

CREATE TABLE IF NOT EXISTS public.flow_contact_turns (
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  contact_id uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  holder uuid NOT NULL,
  lease_until timestamptz NOT NULL,
  PRIMARY KEY (account_id, contact_id)
);
ALTER TABLE public.flow_contact_turns ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.flow_contact_turns FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.flow_contact_turns TO service_role;

-- TRUE when p_holder has the turn now: it was free, its lease had expired, or p_holder already had it.
CREATE OR REPLACE FUNCTION public.flow_turn_acquire(p_account uuid, p_contact uuid, p_holder uuid, p_seconds integer DEFAULT 90)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, pg_temp AS $$
BEGIN
  INSERT INTO public.flow_contact_turns AS t (account_id, contact_id, holder, lease_until)
  VALUES (p_account, p_contact, p_holder, clock_timestamp() + make_interval(secs => greatest(1, least(p_seconds, 600))))
  ON CONFLICT (account_id, contact_id) DO UPDATE SET holder = excluded.holder, lease_until = excluded.lease_until
   WHERE t.holder = excluded.holder OR t.lease_until < clock_timestamp();
  RETURN FOUND;
END;
$$;

-- TRUE while nobody else has taken the turn (an expired but unclaimed turn is still the holder's). Extends the lease.
CREATE OR REPLACE FUNCTION public.flow_turn_renew(p_account uuid, p_contact uuid, p_holder uuid, p_seconds integer DEFAULT 90)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, pg_temp AS $$
BEGIN
  UPDATE public.flow_contact_turns SET lease_until = clock_timestamp() + make_interval(secs => greatest(1, least(p_seconds, 600)))
   WHERE account_id = p_account AND contact_id = p_contact AND holder = p_holder;
  RETURN FOUND;
END;
$$;

CREATE OR REPLACE FUNCTION public.flow_turn_release(p_account uuid, p_contact uuid, p_holder uuid)
RETURNS void LANGUAGE sql SECURITY INVOKER SET search_path = public, pg_temp AS $$
  DELETE FROM public.flow_contact_turns WHERE account_id = p_account AND contact_id = p_contact AND holder = p_holder;
$$;

REVOKE ALL ON FUNCTION public.flow_turn_acquire(uuid, uuid, uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.flow_turn_renew(uuid, uuid, uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.flow_turn_release(uuid, uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.flow_turn_acquire(uuid, uuid, uuid, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.flow_turn_renew(uuid, uuid, uuid, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.flow_turn_release(uuid, uuid, uuid) TO service_role;
