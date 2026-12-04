-- PRODUCTION measurement script, run 2026-12-03 ~23:07Z (during a search spike; host load 6-9 on 4 CPU).
-- It was executed inside:  begin transaction read only; set local statement_timeout='4s'; set local lock_timeout='500ms';  <this>;  rollback;
-- Reference only. No identifiers are hardcoded. Do not run on production without the owner's authorization.
select set_config('qa.acc', s.account_id::text, true) is not null as a, set_config('request.jwt.claims', json_build_object('sub',p.user_id,'role','authenticated')::text, true) is not null as b
  from order_integration_settings s join profiles p on p.account_id=s.account_id and p.operational_role='supervisor' and p.account_role='owner' where s.logistics_mvp_enabled limit 1;
select count(*) flagged_account_conversations from conversations where account_id=current_setting('qa.acc')::uuid;
select stage, count(*) from conversation_routing group by 1 order by 1;
\echo == A. ordering only, RLS bypassed (owner)
explain (analyze, buffers, costs off) select id from conversations where account_id=current_setting('qa.acc')::uuid order by last_message_at desc, id limit 1000;
set local role authenticated;
\echo == B. policy cost on a bounded sample of 2000 rows (authenticated supervisor)
explain (analyze, buffers, costs off) select count(*) from (select 1 from conversations where account_id=current_setting('qa.acc')::uuid limit 2000) s;
\echo == C. plan list (no analyze)
explain (costs off) select * from conversations where account_id=current_setting('qa.acc')::uuid order by last_message_at desc, id limit 1000;
\echo == D. plan search by last_message_text (no analyze)
explain (costs off) select * from conversations where account_id=current_setting('qa.acc')::uuid and last_message_text ilike '%zzqx%' order by last_message_at desc, id limit 1000;
\echo == E. plan dashboard messages (no analyze)
explain (costs off) select created_at, sender_type from messages where created_at >= now() - interval '7 days' order by created_at limit 1000
;
