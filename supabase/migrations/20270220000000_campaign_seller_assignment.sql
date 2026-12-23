-- ============================================================
-- 20270220000000_campaign_seller_assignment
--
-- A Meta campaign gets ONE seller. A conversation opened by an ad of that campaign is assigned to them.
-- Additive: visibility policies are NOT touched; an account without rows in meta_campaign_sellers behaves as before,
-- except for the manual-assignment check (section 5).
--
-- Rules
--   * Seller: member of the account, account role owner/admin/agent, area commercial or supervisor. Never logistics.
--   * Assigns only an UNASSIGNED conversation whose routing stage is not 'logistics'. The first assignment stays.
--   * Nothing is retroactive: the only deferred work is a lead whose ad was not in the synced catalog yet.
--
-- Deploy order: BEFORE the application image. Rollback: supabase/rollback/20270220000000_campaign_seller_assignment_rollback.sql
-- ============================================================
SET lock_timeout = '5s';

-- 1. Who sells each campaign. Server only: the API (service role) is the single reader and writer.
CREATE TABLE IF NOT EXISTS public.meta_campaign_sellers (
  account_id     UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  campaign_id    TEXT NOT NULL CHECK (campaign_id ~ '^[0-9]{6,25}$'),
  seller_user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  updated_by     UUID,
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, campaign_id)
);
ALTER TABLE public.meta_campaign_sellers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.meta_campaign_sellers FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.meta_campaign_sellers TO service_role;

-- 2. Leads whose ad the catalog did not know yet (it syncs hourly).
CREATE TABLE IF NOT EXISTS public.campaign_assignment_pending (
  conversation_id UUID PRIMARY KEY REFERENCES public.conversations(id) ON DELETE CASCADE,
  account_id      UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  ad_id           TEXT NOT NULL,
  arrived_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE public.campaign_assignment_pending ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.campaign_assignment_pending FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.campaign_assignment_pending TO service_role;

CREATE OR REPLACE FUNCTION public.campaign_seller_eligible(p_account UUID, p_user UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM profiles p
     WHERE p.account_id = p_account AND p.user_id = p_user
       AND p.account_role IN ('owner', 'admin', 'agent')
       AND p.operational_role IN ('commercial', 'supervisor'))
$$;
REVOKE ALL ON FUNCTION public.campaign_seller_eligible(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.campaign_seller_eligible(UUID, UUID) TO service_role;

-- 3. Assignment. The UPDATE is conditional, so two arrivals (or a person) cannot overwrite each other.
CREATE OR REPLACE FUNCTION public.apply_campaign_seller(p_account UUID, p_conversation UUID, p_campaign TEXT)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_seller UUID; v_done BOOLEAN; v_assignee UUID;
BEGIN
  SELECT seller_user_id INTO v_seller FROM meta_campaign_sellers WHERE account_id = p_account AND campaign_id = p_campaign;
  IF v_seller IS NULL THEN RETURN 'campaign_without_seller'; END IF;
  IF NOT campaign_seller_eligible(p_account, v_seller) THEN RETURN 'seller_not_eligible'; END IF;

  -- Read by the notification trigger: an automatic assignment does not notify.
  PERFORM set_config('wacrm.assignment_source', 'campaign', TRUE);
  UPDATE conversations c SET assigned_agent_id = v_seller
   WHERE c.id = p_conversation AND c.account_id = p_account AND c.assigned_agent_id IS NULL
     AND NOT EXISTS (SELECT 1 FROM conversation_routing r
                      WHERE r.conversation_id = c.id AND r.account_id = p_account AND r.stage = 'logistics');
  v_done := FOUND;
  PERFORM set_config('wacrm.assignment_source', '', TRUE);
  IF v_done THEN RETURN 'assigned'; END IF;

  SELECT assigned_agent_id INTO v_assignee FROM conversations WHERE id = p_conversation AND account_id = p_account;
  IF NOT FOUND THEN RETURN 'conversation_not_found'; END IF;
  RETURN CASE WHEN v_assignee IS NULL THEN 'logistics_stage' ELSE 'already_assigned' END;
END $$;
REVOKE ALL ON FUNCTION public.apply_campaign_seller(UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.assign_conversation_from_campaign(p_account UUID, p_conversation UUID, p_ad_id TEXT)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_campaign TEXT;
BEGIN
  IF NULLIF(btrim(p_ad_id), '') IS NULL THEN RETURN 'no_ad'; END IF;
  IF NOT EXISTS (SELECT 1 FROM meta_campaign_sellers WHERE account_id = p_account) THEN RETURN 'no_sellers'; END IF;
  SELECT campaign_id INTO v_campaign FROM meta_ads_ads WHERE account_id = p_account AND ad_id = p_ad_id;
  IF v_campaign IS NULL THEN
    INSERT INTO campaign_assignment_pending (conversation_id, account_id, ad_id)
      SELECT c.id, c.account_id, p_ad_id FROM conversations c
       WHERE c.id = p_conversation AND c.account_id = p_account AND c.assigned_agent_id IS NULL
      ON CONFLICT (conversation_id) DO NOTHING;
    RETURN 'campaign_unknown';
  END IF;
  RETURN apply_campaign_seller(p_account, p_conversation, v_campaign);
END $$;
REVOKE ALL ON FUNCTION public.assign_conversation_from_campaign(UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assign_conversation_from_campaign(UUID, UUID, TEXT) TO service_role;

-- 4. Second pass, run after the catalog sync. A seller chosen AFTER the lead arrived does not claim it.
CREATE OR REPLACE FUNCTION public.retry_campaign_assignments(p_limit INTEGER DEFAULT 500)
RETURNS INTEGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r RECORD; v_assigned INTEGER := 0;
BEGIN
  DELETE FROM campaign_assignment_pending WHERE arrived_at < now() - interval '48 hours';
  FOR r IN
    SELECT p.conversation_id, p.account_id, p.arrived_at, a.campaign_id
      FROM campaign_assignment_pending p
      JOIN meta_ads_ads a ON a.account_id = p.account_id AND a.ad_id = p.ad_id
     WHERE a.campaign_id IS NOT NULL
     ORDER BY p.arrived_at
     LIMIT GREATEST(p_limit, 0)
       FOR UPDATE OF p SKIP LOCKED
  LOOP
    IF EXISTS (SELECT 1 FROM meta_campaign_sellers s
                WHERE s.account_id = r.account_id AND s.campaign_id = r.campaign_id AND s.updated_at <= r.arrived_at) THEN
      IF apply_campaign_seller(r.account_id, r.conversation_id, r.campaign_id) = 'assigned' THEN v_assigned := v_assigned + 1; END IF;
    END IF;
    DELETE FROM campaign_assignment_pending WHERE conversation_id = r.conversation_id;
  END LOOP;
  RETURN v_assigned;
END $$;
REVOKE ALL ON FUNCTION public.retry_campaign_assignments(INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retry_campaign_assignments(INTEGER) TO service_role;

-- 5. Assignment by a signed-in user: the target must be a member; with operational areas on, it must be an eligible seller.
--    Server writers (auth.uid() IS NULL) keep their behaviour.
CREATE OR REPLACE FUNCTION public.conversations_check_assignee()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NULL OR NEW.assigned_agent_id IS NULL THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' AND NEW.assigned_agent_id IS NOT DISTINCT FROM OLD.assigned_agent_id THEN RETURN NEW; END IF;
  IF EXISTS (SELECT 1 FROM order_integration_settings s WHERE s.account_id = NEW.account_id AND s.logistics_mvp_enabled) THEN
    IF campaign_seller_eligible(NEW.account_id, NEW.assigned_agent_id) THEN RETURN NEW; END IF;
  ELSIF EXISTS (SELECT 1 FROM profiles p WHERE p.account_id = NEW.account_id AND p.user_id = NEW.assigned_agent_id) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'assignee_not_eligible' USING ERRCODE = '23514';
END $$;
DROP TRIGGER IF EXISTS conversations_check_assignee ON public.conversations;
CREATE TRIGGER conversations_check_assignee
  BEFORE INSERT OR UPDATE OF assigned_agent_id ON public.conversations
  FOR EACH ROW EXECUTE FUNCTION public.conversations_check_assignee();

-- 6. Same notification trigger as 027, silent for campaign assignments (hundreds a day).
DROP TRIGGER IF EXISTS on_conversation_assigned ON public.conversations;
CREATE TRIGGER on_conversation_assigned
  AFTER INSERT OR UPDATE OF assigned_agent_id ON public.conversations
  FOR EACH ROW
  WHEN (current_setting('wacrm.assignment_source', TRUE) IS DISTINCT FROM 'campaign')
  EXECUTE FUNCTION public.notify_conversation_assigned();

-- 7. Inbox: filter by seller, and "unassigned" (only chats in Comercial's stages). SQL + INVOKER + no SET so it inlines:
--    row level security, ordering and paging apply to it exactly as to the table.
CREATE INDEX IF NOT EXISTS conversations_account_assignee_idx
  ON public.conversations (account_id, assigned_agent_id, last_message_at DESC, id);

CREATE OR REPLACE FUNCTION public.inbox_unassigned_conversations(p_account UUID)
RETURNS SETOF public.conversations LANGUAGE sql STABLE SECURITY INVOKER AS $$
  SELECT c.* FROM public.conversations c
   WHERE c.account_id = p_account AND c.assigned_agent_id IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.conversation_routing r
                      WHERE r.conversation_id = c.id AND r.account_id = p_account AND r.stage = 'logistics')
$$;
REVOKE ALL ON FUNCTION public.inbox_unassigned_conversations(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.inbox_unassigned_conversations(UUID) TO authenticated, service_role;

-- 8. Members for the Inbox filter, labels and picker. `eligible` is the rule of section 5.
CREATE OR REPLACE FUNCTION public.inbox_assignees(p_account UUID)
RETURNS TABLE (user_id UUID, full_name TEXT, eligible BOOLEAN)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT p.user_id, p.full_name,
         NOT EXISTS (SELECT 1 FROM order_integration_settings s WHERE s.account_id = p_account AND s.logistics_mvp_enabled)
         OR campaign_seller_eligible(p_account, p.user_id)
    FROM profiles p
   WHERE p.account_id = p_account AND is_account_member(p_account)
   ORDER BY p.full_name
$$;
REVOKE ALL ON FUNCTION public.inbox_assignees(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.inbox_assignees(UUID) TO authenticated;

-- 9. The configuration screen: campaigns that are active, brought leads in 14 days, or already have a seller.
CREATE OR REPLACE FUNCTION public.campaign_seller_overview(p_account UUID)
RETURNS TABLE (campaign_id TEXT, name TEXT, effective_status TEXT, leads_14d BIGINT, seller_user_id UUID)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH known AS (
    SELECT c.campaign_id, c.name, c.effective_status FROM meta_ads_campaigns c WHERE c.account_id = p_account
    UNION ALL
    SELECT a.campaign_id, max(a.campaign_name), NULL FROM meta_ads_ads a
     WHERE a.account_id = p_account AND a.campaign_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM meta_ads_campaigns c WHERE c.account_id = p_account AND c.campaign_id = a.campaign_id)
     GROUP BY a.campaign_id
  ), leads AS (
    SELECT a.campaign_id, count(*) AS n FROM contact_ad_attributions t
      JOIN meta_ads_ads a ON a.account_id = t.account_id AND a.ad_id = t.source_id
     WHERE t.account_id = p_account AND t.captured_at > now() - interval '14 days'
     GROUP BY a.campaign_id
  )
  SELECT k.campaign_id, k.name, k.effective_status, COALESCE(l.n, 0), s.seller_user_id
    FROM known k
    LEFT JOIN leads l ON l.campaign_id = k.campaign_id
    LEFT JOIN meta_campaign_sellers s ON s.account_id = p_account AND s.campaign_id = k.campaign_id
   WHERE k.effective_status = 'ACTIVE' OR l.n IS NOT NULL OR s.seller_user_id IS NOT NULL
   ORDER BY 4 DESC, 2
$$;
REVOKE ALL ON FUNCTION public.campaign_seller_overview(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.campaign_seller_overview(UUID) TO service_role;

RESET lock_timeout;
