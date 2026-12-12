-- POST-FIX-02 / quick replies that mark "Pago pendiente 24 h".
-- ADDITIVE and MINIMAL: one boolean column (default false = nothing changes for any existing row) and a
-- guard trigger. The flag is set ONLY by the application server after an explicit owner/admin/supervisor
-- check (service role). A browser session (role authenticated/anon, i.e. the RLS-scoped client) can never
-- write it: the quick_replies UPDATE/INSERT policies allow any agent, so the guard closes that path.
-- Only plain-text quick replies can carry the flag.
BEGIN;

ALTER TABLE public.quick_replies
  ADD COLUMN IF NOT EXISTS mark_payment_pending boolean NOT NULL DEFAULT false;

DO $$ BEGIN
  ALTER TABLE public.quick_replies
    ADD CONSTRAINT quick_replies_payment_marker_text_only CHECK (NOT mark_payment_pending OR kind = 'text');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

CREATE OR REPLACE FUNCTION public.quick_replies_guard_payment_marker()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    IF TG_OP = 'INSERT' AND NEW.mark_payment_pending THEN
      RAISE EXCEPTION 'mark_payment_pending can only be set by the server' USING ERRCODE = '42501';
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.mark_payment_pending IS DISTINCT FROM OLD.mark_payment_pending THEN
      RAISE EXCEPTION 'mark_payment_pending can only be changed by the server' USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_quick_replies_guard_payment_marker ON public.quick_replies;
CREATE TRIGGER trg_quick_replies_guard_payment_marker
  BEFORE INSERT OR UPDATE ON public.quick_replies
  FOR EACH ROW EXECUTE FUNCTION public.quick_replies_guard_payment_marker();

COMMENT ON COLUMN public.quick_replies.mark_payment_pending IS
  'When true, sending this (text) quick reply from the inbox, unedited, writes the commercial_payment_pending 24 h marker after Meta confirms the send. Server-written only.';

COMMIT;
