-- Constrain customer-template functions to a dedicated non-login, non-superuser owner.
-- Existing data, template content, delivery status and function signatures remain unchanged.
BEGIN;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'wacrm_customer_template_owner') THEN
    RAISE EXCEPTION 'wacrm_customer_template_owner already exists; inspect privileges before proceeding';
  END IF;
END $$;
CREATE ROLE wacrm_customer_template_owner NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public TO wacrm_customer_template_owner;
GRANT SELECT ON public.order_logistics, public.order_documents, public.order_confirmations, public.order_logistics_settings TO wacrm_customer_template_owner;
GRANT SELECT, INSERT, UPDATE ON public.order_customer_template_dispatches TO wacrm_customer_template_owner;
GRANT EXECUTE ON FUNCTION public.order_logistics_actor(uuid, uuid), public.order_logistics_require_order(uuid, uuid) TO wacrm_customer_template_owner;

-- Dedicated role can access only the tables required by the four internal functions.
-- It cannot log in and has no members; browser users do not inherit these policies.
CREATE POLICY customer_template_owner_logistics ON public.order_logistics FOR SELECT TO wacrm_customer_template_owner USING (true);
CREATE POLICY customer_template_owner_documents ON public.order_documents FOR SELECT TO wacrm_customer_template_owner USING (true);
CREATE POLICY customer_template_owner_orders ON public.order_confirmations FOR SELECT TO wacrm_customer_template_owner USING (true);
CREATE POLICY customer_template_owner_settings ON public.order_logistics_settings FOR SELECT TO wacrm_customer_template_owner USING (true);
CREATE POLICY customer_template_owner_dispatch ON public.order_customer_template_dispatches FOR ALL TO wacrm_customer_template_owner USING (true) WITH CHECK (true);

-- Explicit correlation: the account on the related order must match the outer dispatch.
DROP POLICY IF EXISTS order_customer_template_dispatches_select ON public.order_customer_template_dispatches;
CREATE POLICY order_customer_template_dispatches_select ON public.order_customer_template_dispatches
  FOR SELECT TO authenticated USING (
    public.order_logistics_access(order_customer_template_dispatches.account_id)
    AND EXISTS (
      SELECT 1 FROM public.order_confirmations o
      WHERE o.id = order_customer_template_dispatches.order_id
        AND o.account_id = order_customer_template_dispatches.account_id
    )
  );

-- ALTER OWNER requires CREATE on the target schema; revoke it in the same migration.
GRANT CREATE ON SCHEMA public TO wacrm_customer_template_owner;
-- PostgreSQL 16+ requires the executor to have SET ROLE when changing ownership.
DO $$
BEGIN
  IF current_setting('server_version_num')::integer >= 160000 THEN
    EXECUTE format('GRANT wacrm_customer_template_owner TO %I WITH SET TRUE', current_user);
  ELSE
    EXECUTE format('GRANT wacrm_customer_template_owner TO %I', current_user);
  END IF;
END $$;
ALTER FUNCTION public.begin_order_customer_template(uuid,uuid,uuid,text) OWNER TO wacrm_customer_template_owner;
ALTER FUNCTION public.mark_order_customer_template_sending(uuid,uuid,uuid) OWNER TO wacrm_customer_template_owner;
ALTER FUNCTION public.finish_order_customer_template(uuid,uuid,uuid,text,uuid,text,text) OWNER TO wacrm_customer_template_owner;
ALTER FUNCTION public.resolve_order_customer_template(uuid,uuid,uuid,text) OWNER TO wacrm_customer_template_owner;
REVOKE CREATE ON SCHEMA public FROM wacrm_customer_template_owner;
-- The local Supabase bootstrap may auto-grant newly-created roles to postgres.
-- This role is new; remove all automatically granted memberships before the
-- executor relinquishes its own temporary administrative membership.
DO $$
DECLARE member_name text;
BEGIN
  FOR member_name IN
    SELECT member.rolname FROM pg_auth_members m
    JOIN pg_roles parent ON parent.oid = m.roleid
    JOIN pg_roles member ON member.oid = m.member
    WHERE parent.rolname = 'wacrm_customer_template_owner' AND member.rolname <> current_user
  LOOP
    EXECUTE format('REVOKE wacrm_customer_template_owner FROM %I', member_name);
  END LOOP;
END $$;
REVOKE wacrm_customer_template_owner FROM CURRENT_USER;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_auth_members m JOIN pg_roles p ON p.oid = m.roleid WHERE p.rolname = 'wacrm_customer_template_owner') THEN
    RAISE EXCEPTION 'template owner role still has members: %, current user: %', (SELECT string_agg(member.rolname || ':super=' || member.rolsuper::text || ':grantor=' || grantor.rolname, ',') FROM pg_auth_members m JOIN pg_roles parent ON parent.oid=m.roleid JOIN pg_roles member ON member.oid=m.member JOIN pg_roles grantor ON grantor.oid=m.grantor WHERE parent.rolname='wacrm_customer_template_owner'), current_user;
  END IF;
END $$;

REVOKE ALL ON FUNCTION public.begin_order_customer_template(uuid,uuid,uuid,text), public.mark_order_customer_template_sending(uuid,uuid,uuid),
  public.finish_order_customer_template(uuid,uuid,uuid,text,uuid,text,text), public.resolve_order_customer_template(uuid,uuid,uuid,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.begin_order_customer_template(uuid,uuid,uuid,text), public.mark_order_customer_template_sending(uuid,uuid,uuid),
  public.finish_order_customer_template(uuid,uuid,uuid,text,uuid,text,text), public.resolve_order_customer_template(uuid,uuid,uuid,text)
  TO service_role;

COMMIT;
