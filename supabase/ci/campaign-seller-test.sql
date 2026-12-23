-- Behaviour test for 20270220000000_campaign_seller_assignment. Needs a database with ALL migrations applied:
--   psql -v ON_ERROR_STOP=1 -f supabase/ci/campaign-seller-test.sql
-- One transaction ending in ROLLBACK, synthetic users/accounts only.
BEGIN;
CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;
CREATE FUNCTION pg_temp.expect(label text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'CAMPAIGN_SELLER FAIL [%]: got % want %', label, got, want; END IF;
END $$;
CREATE FUNCTION pg_temp.assignee(k text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT i.k FROM ids i WHERE i.v = c.assigned_agent_id), 'none') FROM conversations c WHERE c.id = pg_temp.uid($1)
$$;
CREATE FUNCTION pg_temp.arrive(conv text, ad text) RETURNS text LANGUAGE sql AS $$
  SELECT assign_conversation_from_campaign(pg_temp.uid('acc'), pg_temp.uid(conv), ad)
$$;

DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid; c uuid; conv uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','sup','comm','comm2','logi','view','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'cs-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc FROM profiles WHERE user_id = pg_temp.uid('owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = pg_temp.uid('foreign');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','comm','comm2','logi','view'));
  UPDATE profiles SET account_role = 'viewer' WHERE user_id = pg_temp.uid('view');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = pg_temp.uid('sup');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('comm','comm2','view','foreign'));
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.uid('logi');
  INSERT INTO order_integration_settings (account_id, logistics_mvp_enabled) VALUES (acc, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;

  FOREACH kk IN ARRAY ARRAY['c1','c2','c3','c4','c5','c6','logchat'] LOOP
    c := gen_random_uuid(); conv := gen_random_uuid();
    INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c, pg_temp.uid('owner'), acc, '5199' || floor(random()*1e8)::int, 'CS ' || kk);
    INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (conv, pg_temp.uid('owner'), acc, c);
    INSERT INTO ids VALUES (kk, conv);
  END LOOP;
  INSERT INTO conversation_routing (conversation_id, account_id, stage) VALUES (pg_temp.uid('logchat'), acc, 'logistics');
  INSERT INTO meta_ads_ads (account_id, ad_id, campaign_id, campaign_name) VALUES
    (acc, '1000001', '2000001', 'A'), (acc, '1000002', '2000002', 'B'), (acc, '1000003', '2000003', 'No seller');
END $$;

-- Without any configured campaign nothing happens.
SELECT pg_temp.expect('no sellers', pg_temp.arrive('c1', '1000001'), 'no_sellers');

INSERT INTO meta_campaign_sellers (account_id, campaign_id, seller_user_id, updated_at) VALUES
  (pg_temp.uid('acc'), '2000001', pg_temp.uid('comm'), now() - interval '1 hour'),
  (pg_temp.uid('acc'), '2000002', pg_temp.uid('comm2'), now() - interval '1 hour');

SELECT pg_temp.expect('assigns', pg_temp.arrive('c1', '1000001'), 'assigned');
SELECT pg_temp.expect('assignee', pg_temp.assignee('c1'), 'comm');
SELECT pg_temp.expect('silent', (SELECT count(*)::text FROM notifications WHERE conversation_id = pg_temp.uid('c1')), '0');
SELECT pg_temp.expect('repeat', pg_temp.arrive('c1', '1000001'), 'already_assigned');
SELECT pg_temp.expect('other campaign keeps first', pg_temp.arrive('c1', '1000002'), 'already_assigned');
SELECT pg_temp.expect('still first', pg_temp.assignee('c1'), 'comm');
SELECT pg_temp.expect('logistics stage', pg_temp.arrive('logchat', '1000001'), 'logistics_stage');
SELECT pg_temp.expect('campaign without seller', pg_temp.arrive('c2', '1000003'), 'campaign_without_seller');
SELECT pg_temp.expect('cross account', assign_conversation_from_campaign(pg_temp.uid('acc_f'), pg_temp.uid('c2'), '1000001'), 'no_sellers');
SELECT pg_temp.expect('no ad', pg_temp.arrive('c2', ''), 'no_ad');

DO $$
DECLARE who text;
BEGIN
  FOREACH who IN ARRAY ARRAY['logi','view','foreign','owner'] LOOP
    UPDATE meta_campaign_sellers SET seller_user_id = pg_temp.uid(who) WHERE campaign_id = '2000002';
    PERFORM pg_temp.expect('not eligible ' || who, pg_temp.arrive('c2', '1000002'), 'seller_not_eligible');
  END LOOP;
  UPDATE meta_campaign_sellers SET seller_user_id = pg_temp.uid('sup') WHERE campaign_id = '2000002';
  PERFORM pg_temp.expect('supervisor sells', pg_temp.arrive('c2', '1000002'), 'assigned');
END $$;

-- An ad the catalog does not know yet is retried once it syncs.
SELECT pg_temp.expect('unknown', pg_temp.arrive('c3', '1000009'), 'campaign_unknown');
SELECT pg_temp.expect('unknown again', pg_temp.arrive('c4', '1000008'), 'campaign_unknown');
SELECT pg_temp.expect('nothing yet', retry_campaign_assignments()::text, '0');
INSERT INTO meta_ads_ads (account_id, ad_id, campaign_id) VALUES (pg_temp.uid('acc'), '1000009', '2000001'), (pg_temp.uid('acc'), '1000008', '2000004');
-- Campaign 2000004 gets its seller AFTER the lead arrived: not retroactive.
INSERT INTO meta_campaign_sellers (account_id, campaign_id, seller_user_id, updated_at)
  VALUES (pg_temp.uid('acc'), '2000004', pg_temp.uid('comm'), clock_timestamp() + interval '1 minute');
SELECT pg_temp.expect('retried', retry_campaign_assignments()::text, '1');
SELECT pg_temp.expect('retried assignee', pg_temp.assignee('c3'), 'comm');
SELECT pg_temp.expect('not retroactive', pg_temp.assignee('c4'), 'none');
SELECT pg_temp.expect('queue drained', (SELECT count(*)::text FROM campaign_assignment_pending), '0');

SELECT pg_temp.expect('overview leads only configured or active',
  (SELECT count(*)::text FROM campaign_seller_overview(pg_temp.uid('acc'))), '3');

-- Signed-in users: eligible targets only, and the unassigned list excludes the logistics stage.
DO $$
DECLARE r text;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.uid('sup'), 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.uid('sup')::text, TRUE);
END $$;
CREATE FUNCTION pg_temp.manual(conv text, who text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  UPDATE conversations SET assigned_agent_id = pg_temp.uid(who) WHERE id = pg_temp.uid(conv);
  RETURN 'OK';
EXCEPTION WHEN OTHERS THEN RETURN SQLERRM;
END $$;
SELECT pg_temp.expect('manual commercial', pg_temp.manual('c5', 'comm'), 'OK');
SELECT pg_temp.expect('manual notifies', (SELECT count(*)::text FROM notifications WHERE conversation_id = pg_temp.uid('c5')), '1');
SELECT pg_temp.expect('manual logistics', pg_temp.manual('c5', 'logi'), 'assignee_not_eligible');
SELECT pg_temp.expect('manual viewer', pg_temp.manual('c5', 'view'), 'assignee_not_eligible');
SELECT pg_temp.expect('manual foreign', pg_temp.manual('c5', 'foreign'), 'assignee_not_eligible');

SELECT pg_temp.expect('roster eligible',
  (SELECT string_agg(i.k, ',' ORDER BY i.k) FROM inbox_assignees(pg_temp.uid('acc')) a JOIN ids i ON i.v = a.user_id WHERE a.eligible), 'comm,comm2,sup');
SELECT pg_temp.expect('roster of another account', (SELECT count(*)::text FROM inbox_assignees(pg_temp.uid('acc_f'))), '0');

-- Row level security still applies through the function (needs the table grants production has).
GRANT SELECT ON public.conversations, public.conversation_routing TO authenticated;
CREATE TEMP TABLE seen (n bigint);
GRANT ALL ON seen TO authenticated;
GRANT SELECT ON ids TO authenticated;
SET LOCAL ROLE authenticated;
INSERT INTO seen SELECT count(*) FROM public.inbox_unassigned_conversations((SELECT v FROM ids WHERE k = 'acc'));
RESET ROLE;
SELECT pg_temp.expect('unassigned excludes assigned and logistics', (SELECT n::text FROM seen), '2');

DO $$ BEGIN RAISE NOTICE 'CAMPAIGN_SELLER_SQL: ALL PASS'; END $$;
ROLLBACK;
