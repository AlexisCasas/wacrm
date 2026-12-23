-- Rollback of 20270220000000. Return the application image first. Assignments already written stay.
-- Dropping the two tables loses the campaign → seller configuration.
BEGIN;
DROP TRIGGER IF EXISTS conversations_check_assignee ON public.conversations;
DROP TRIGGER IF EXISTS on_conversation_assigned ON public.conversations;
CREATE TRIGGER on_conversation_assigned
  AFTER INSERT OR UPDATE OF assigned_agent_id ON public.conversations
  FOR EACH ROW EXECUTE FUNCTION public.notify_conversation_assigned();
DROP FUNCTION IF EXISTS public.conversations_check_assignee();
DROP FUNCTION IF EXISTS public.campaign_seller_overview(UUID);
DROP FUNCTION IF EXISTS public.inbox_assignees(UUID);
DROP FUNCTION IF EXISTS public.inbox_unassigned_conversations(UUID);
DROP FUNCTION IF EXISTS public.retry_campaign_assignments(INTEGER);
DROP FUNCTION IF EXISTS public.assign_conversation_from_campaign(UUID, UUID, TEXT);
DROP FUNCTION IF EXISTS public.apply_campaign_seller(UUID, UUID, TEXT);
DROP FUNCTION IF EXISTS public.campaign_seller_eligible(UUID, UUID);
DROP INDEX IF EXISTS public.conversations_account_assignee_idx;
DROP TABLE IF EXISTS public.campaign_assignment_pending;
DROP TABLE IF EXISTS public.meta_campaign_sellers;
COMMIT;
