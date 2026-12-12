-- Disposable CI, BEFORE the repair: the database must look exactly like production did on 2026-12-07 (function bodies by md5, owners, missing grants).
-- The md5 values were read from production with a read-only query.
DO $$
DECLARE r record; v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('begin_order_customer_template', '345dc41a163530b120c3708473fda078', 'wacrm_customer_template_owner'),
    ('mark_order_customer_template_sending', '915eb2017304bdc73edd48ae87e7022c', 'wacrm_customer_template_owner'),
    ('finish_order_customer_template', '514e8aafd21c96a9818796c38e611fbf', 'wacrm_customer_template_owner'),
    ('resolve_order_customer_template', '028350eb6c908d495be827b0ce35fd13', 'wacrm_customer_template_owner'),
    ('order_logistics_lock', '64f5c8ff1b074deadf97d3d16c97b685', 'postgres'),
    ('order_logistics_ready_from_voucher_dispatch', 'c2a443c9c7efcc6333fa0a9efb809e53', 'postgres'),
    ('order_logistics_actor', 'a7594db9f947d2830086fa985b3d8be3', 'postgres'),
    ('order_voucher_notice_sent', '21a821a1e8ea4b8ab49254709c7f1cce', NULL),
    ('order_state_logistics', '76ab21918646e1e2ae33b971262c4d74', NULL),
    ('order_ui_status', 'cb4842a5d24024889183934d5226048e', NULL)
  ) AS t(fn, md5, owner)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = r.fn
       AND (r.owner IS NULL OR p.proowner = r.owner::regrole);
    IF v_md5 IS DISTINCT FROM r.md5 THEN RAISE EXCEPTION 'not production parity: % (got %)', r.fn, v_md5; END IF;
  END LOOP;
  IF has_function_privilege('wacrm_customer_template_owner', 'public.order_logistics_lock(uuid)', 'EXECUTE')
     OR has_function_privilege('wacrm_customer_template_owner', 'public.order_logistics_ready_from_voucher_dispatch(uuid,uuid,text,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'the regression is not present: the grants already exist';
  END IF;
END $$;
