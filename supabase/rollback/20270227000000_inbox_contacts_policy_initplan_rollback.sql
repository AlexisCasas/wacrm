-- Restores contacts_select exactly as 017_account_sharing created it, then drops the helper.
BEGIN;
ALTER POLICY contacts_select ON public.contacts USING (is_account_member(account_id));
DROP FUNCTION IF EXISTS public.member_account_ids();
COMMIT;
