-- RELEASE-06A: a database built from this repository must match what production runs for the objects that had drifted.
-- Every expected value was read from production on 2026-12-13 with a read-only catalog query (revision 2fe17591). This script reads only.
-- If you change one of these objects on purpose, update its line here in the same pull request.
SET search_path = public;

CREATE TEMP TABLE expected_live (object text PRIMARY KEY, fingerprint text NOT NULL);
INSERT INTO expected_live VALUES
    ($q$column bsuid_logistics_settings.auto_authorize$q$, $q$boolean notnull=true default=false$q$),
    ($q$column order_recipient_phones.account_id$q$, $q$uuid notnull=true default=-$q$),
    ($q$column order_recipient_phones.created_at$q$, $q$timestamp with time zone notnull=true default=now()$q$),
    ($q$column order_recipient_phones.order_id$q$, $q$uuid notnull=true default=-$q$),
    ($q$column order_recipient_phones.phone$q$, $q$text notnull=true default=-$q$),
    ($q$column order_recipient_phones.phone_digits$q$, $q$text notnull=false default=order_phone_digits(phone)$q$),
    ($q$column order_recipient_phones.set_by$q$, $q$uuid notnull=true default=-$q$),
    ($q$column order_recipient_phones.set_by_name$q$, $q$text notnull=true default=-$q$),
    ($q$column order_recipient_phones.updated_at$q$, $q$timestamp with time zone notnull=true default=now()$q$),
    ($q$column order_shipments.historical_first_status_pending$q$, $q$boolean notnull=true default=false$q$),
    ($q$column order_shipments.historical_silent_episode$q$, $q$integer notnull=false default=-$q$),
    ($q$constraint order_recipient_phones_form$q$, $q$CHECK (((btrim(phone) <> ''::text) AND (char_length(phone) <= 40) AND ((char_length(order_phone_digits(phone)) >= 8) AND (char_length(order_phone_digits(phone)) <= 15))))$q$),
    ($q$constraint order_recipient_phones_order_fk$q$, $q$FOREIGN KEY (order_id, account_id) REFERENCES order_confirmations(id, account_id) ON DELETE CASCADE$q$),
    ($q$constraint order_recipient_phones_pkey$q$, $q$PRIMARY KEY (order_id)$q$),
    ($q$function bsuid_logistics_send_check(p_account_id uuid, p_contact_id uuid, p_message_id uuid, p_conversation_id uuid, p_template_name text, p_template_language text, p_claim_token uuid, p_bsuid text, p_now timestamp with time zone)$q$, $q$12c8c4a2cc4159c20d2e3a58d2a358ea definer v search_path=public, extensions owner=postgres anon=false auth=false service=true$q$),
    ($q$function evaluate_pickup_day15(p_now timestamp with time zone, p_days integer)$q$, $q$f3b5313e2f6ce73813a71169b3dad5b2 definer v search_path=public owner=postgres anon=false auth=false service=true$q$),
    ($q$function inbox_conversation_order_states(p_account_id uuid, p_conversation_ids uuid[])$q$, $q$2ca9354315bfb1339afb6175c82c5bdc invoker s - owner=postgres anon=false auth=true service=true$q$),
    ($q$function incorporate_logistics_history(p_account uuid, p_actor uuid, p_items jsonb, p_manifest_sha256 text, p_note text, p_limit integer, p_now timestamp with time zone)$q$, $q$05f8c12bd53b41bd864b4fed12ae48d6 definer v search_path=public;lock_timeout=5s;statement_timeout=30s owner=postgres anon=false auth=false service=true$q$),
    ($q$function order_shipments_apply_voucher(p_account uuid, p_order uuid, p_actor uuid, p_historical boolean, p_now timestamp with time zone)$q$, $q$51561652e928a237f116ff57a7600ddb definer v search_path=public owner=postgres anon=false auth=false service=false$q$),
    ($q$function order_shipments_arrival_message()$q$, $q$b4cb9beb0c58442be8976a4c8f33bff7 definer v search_path=public owner=postgres anon=false auth=false service=false$q$),
    ($q$function order_shipments_mark_historical_first_status()$q$, $q$e57b049ea139ffc24b0e2e9b4c6ae3ed definer v search_path=public owner=postgres anon=false auth=false service=false$q$),
    ($q$function reconcile_shalom_historical_selected(p_account uuid, p_actor uuid, p_orders uuid[], p_apply boolean, p_now timestamp with time zone)$q$, $q$c53cba515a088db2f01614ec94013f6c definer v search_path=public owner=postgres anon=false auth=false service=true$q$),
    ($q$function search_order_contacts_by_phone_window(p_account uuid, p_phones text[], p_after timestamp with time zone, p_before timestamp with time zone, p_limit integer)$q$, $q$ded824964bda5502a1611456c5a47e27 invoker s search_path=public owner=postgres anon=false auth=true service=true$q$),
    ($q$function set_order_recipient_phone(p_account uuid, p_actor uuid, p_order uuid, p_phone text, p_reason text, p_now timestamp with time zone)$q$, $q$943112e7fedd3bdfe5f460bbe49bcf60 definer v search_path=public owner=postgres anon=false auth=false service=true$q$),
    ($q$index idx_conversations_account_last_message_id$q$, $q$CREATE INDEX idx_conversations_account_last_message_id ON public.conversations USING btree (account_id, last_message_at DESC, id)$q$),
    ($q$index order_recipient_phones_account_digits_idx$q$, $q$CREATE INDEX order_recipient_phones_account_digits_idx ON public.order_recipient_phones USING btree (account_id, phone_digits)$q$),
    ($q$index order_recipient_phones_pkey$q$, $q$CREATE UNIQUE INDEX order_recipient_phones_pkey ON public.order_recipient_phones USING btree (order_id)$q$),
    ($q$policy order_recipient_phones_select$q$, $q$SELECT public is_account_member(account_id, 'agent'::account_role_enum)$q$),
    ($q$rls order_recipient_phones$q$, $q$true$q$),
    ($q$trigger order_shipments_arrival$q$, $q$CREATE TRIGGER order_shipments_arrival AFTER UPDATE ON public.order_shipments FOR EACH ROW WHEN (((new.logistic_status = 'at_destination'::text) AND (old.logistic_status IS DISTINCT FROM 'at_destination'::text))) EXECUTE FUNCTION order_shipments_arrival_message()$q$),
    ($q$trigger order_shipments_historical_first_status$q$, $q$CREATE TRIGGER order_shipments_historical_first_status BEFORE UPDATE OF logistic_status ON public.order_shipments FOR EACH ROW EXECUTE FUNCTION order_shipments_mark_historical_first_status()$q$);

CREATE TEMP VIEW actual_live AS
SELECT object, regexp_replace(fingerprint, '\s+', ' ', 'g') AS fingerprint FROM (
  WITH fn AS (
    SELECT 'function ' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' AS object,
           concat_ws(' ', md5(p.prosrc), CASE WHEN p.prosecdef THEN 'definer' ELSE 'invoker' END, p.provolatile::text, coalesce(array_to_string(p.proconfig, ';'), '-'),
             'owner=' || pg_get_userbyid(p.proowner),
             'anon=' || has_function_privilege('anon', p.oid, 'execute'), 'auth=' || has_function_privilege('authenticated', p.oid, 'execute'),
             'service=' || has_function_privilege('service_role', p.oid, 'execute')) AS fingerprint
      FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('evaluate_pickup_day15', 'order_shipments_arrival_message', 'order_shipments_apply_voucher',
       'bsuid_logistics_send_check', 'search_order_contacts_by_phone_window', 'inbox_conversation_order_states', 'incorporate_logistics_history',
       'order_shipments_mark_historical_first_status', 'reconcile_shalom_historical_selected', 'set_order_recipient_phone')
  ), col AS (
    SELECT 'column ' || c.relname || '.' || a.attname, concat_ws(' ', format_type(a.atttypid, a.atttypmod), 'notnull=' || a.attnotnull, 'default=' || coalesce(pg_get_expr(d.adbin, d.adrelid), '-'))
      FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
     WHERE c.relnamespace = 'public'::regnamespace AND a.attnum > 0 AND NOT a.attisdropped
       AND (c.relname = 'order_recipient_phones' OR (c.relname = 'order_shipments' AND a.attname IN ('historical_silent_episode', 'historical_first_status_pending'))
            OR (c.relname = 'bsuid_logistics_settings' AND a.attname = 'auto_authorize'))
  ), other AS (
    SELECT 'constraint ' || conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = to_regclass('public.order_recipient_phones')
    UNION ALL SELECT 'index ' || indexname, indexdef FROM pg_indexes WHERE schemaname = 'public' AND (tablename = 'order_recipient_phones' OR indexname = 'idx_conversations_account_last_message_id')
    UNION ALL SELECT 'policy ' || policyname, concat_ws(' ', cmd, array_to_string(roles, ','), qual, with_check) FROM pg_policies WHERE schemaname = 'public' AND tablename = 'order_recipient_phones'
    UNION ALL SELECT 'rls order_recipient_phones', relrowsecurity::text FROM pg_class WHERE oid = to_regclass('public.order_recipient_phones')
    UNION ALL SELECT 'trigger ' || tgname, pg_get_triggerdef(oid) FROM pg_trigger WHERE tgname IN ('order_shipments_historical_first_status', 'order_shipments_arrival') AND NOT tgisinternal
  )
  SELECT * FROM fn UNION ALL SELECT * FROM col UNION ALL SELECT * FROM other
) x(object, fingerprint);

DO $$
DECLARE r record; n integer := 0;
BEGIN
  FOR r IN SELECT coalesce(e.object, a.object) AS object, e.fingerprint AS expected, a.fingerprint AS actual
             FROM expected_live e FULL JOIN actual_live a USING (object)
            WHERE e.fingerprint IS DISTINCT FROM a.fingerprint ORDER BY 1
  LOOP
    n := n + 1;
    RAISE WARNING 'DRIFT %: expected [%] got [%]', r.object, coalesce(r.expected, 'absent'), coalesce(r.actual, 'absent');
  END LOOP;
  IF n > 0 THEN RAISE EXCEPTION 'LIVE_SQL_PARITY: % object(s) differ from production', n; END IF;
  RAISE NOTICE 'LIVE_SQL_PARITY=PASS (% objects)', (SELECT count(*) FROM expected_live);
END $$;
