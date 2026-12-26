-- VPS-OPS-05: the Inbox list and its name/phone search timed out (57014) because contacts_select ran is_account_member() once per contact.
-- The caller's account is now read once per statement. Same rows are visible: any profile (any role) of the contact's account.
-- Only contacts_select changes; INSERT/UPDATE policies, conversations and contact_tags are untouched.
BEGIN;

-- Same information is_account_member() already exposes to any caller about itself, so it keeps the same EXECUTE privileges.
CREATE OR REPLACE FUNCTION public.member_account_ids() RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT p.account_id FROM public.profiles p WHERE p.user_id = auth.uid() AND p.account_role IS NOT NULL
$$;
GRANT EXECUTE ON FUNCTION public.member_account_ids() TO PUBLIC;

-- ARRAY(SELECT ...) is uncorrelated: an InitPlan, not one call per row. Only the two expected definitions are accepted.
DO $policy$
DECLARE q text;
BEGIN
  SELECT regexp_replace(pg_get_expr(polqual, polrelid), '\s+', ' ', 'g') INTO q
    FROM pg_policy WHERE polrelid = 'public.contacts'::regclass AND polname = 'contacts_select';
  IF q LIKE '%member_account_ids%' THEN
    RETURN;
  ELSIF q = 'is_account_member(account_id)' THEN
    ALTER POLICY contacts_select ON public.contacts USING (account_id = ANY (ARRAY(SELECT public.member_account_ids())));
  ELSE
    RAISE EXCEPTION 'INBOX-RLS-01: unexpected contacts_select, nothing applied: %', q;
  END IF;
END $policy$;

COMMIT;
