-- Read-only inventory before going back. Phones show their last four digits only; no names, no message content.
\echo '== accounts not off'
SELECT account_id, mode FROM public.account_flow_followup_settings WHERE mode <> 'off' ORDER BY 1;
\echo '== contacts with more than one active run (block restoring the index)'
SELECT r.account_id, r.contact_id, '***' || right(regexp_replace(coalesce(c.phone, ''), '\D', '', 'g'), 4) AS phone,
       r.lane, f.name AS flow, r.current_node_key, r.wait_until, r.started_at
  FROM public.flow_runs r
  JOIN public.flows f ON f.id = r.flow_id
  LEFT JOIN public.contacts c ON c.id = r.contact_id
 WHERE r.status = 'active' AND EXISTS (SELECT 1 FROM public.flow_runs o WHERE o.status = 'active' AND o.account_id = r.account_id AND o.contact_id = r.contact_id AND o.id <> r.id)
 ORDER BY r.account_id, r.contact_id, r.lane;
\echo '== active follow-up or reminder runs (block going back to an image without lanes)'
SELECT account_id, lane, count(*) FROM public.flow_runs WHERE status = 'active' AND lane <> 'main' GROUP BY 1, 2 ORDER BY 1, 2;
\echo '== queue: pending, and results nobody has looked at'
SELECT account_id, contact_id, state, stage, review_reason, reviewed_at IS NOT NULL AS seen, count(*)
  FROM public.flow_inbound_queue WHERE state <> 'done' GROUP BY 1, 2, 3, 4, 5, 6 ORDER BY 1, 2;
