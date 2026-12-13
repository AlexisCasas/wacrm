-- Disposable QA only. Keep the RPC server-only and the nested helpers private.
do $$
begin
  if not has_function_privilege('service_role','public.order_admin_close_eligibility(uuid,uuid,uuid)','EXECUTE')
    or has_function_privilege('anon','public.order_admin_close_eligibility(uuid,uuid,uuid)','EXECUTE')
    or has_function_privilege('authenticated','public.order_admin_close_eligibility(uuid,uuid,uuid)','EXECUTE')
    or has_function_privilege('service_role','public.order_logistics_actor(uuid,uuid)','EXECUTE')
    or has_function_privilege('service_role','public.order_logistics_require_order(uuid,uuid)','EXECUTE') then
    raise exception 'FIN-FIX-02 ACL mismatch';
  end if;
  if not exists (select 1 from pg_proc where oid = 'public.order_admin_close_eligibility(uuid,uuid,uuid)'::regprocedure and prosecdef and proowner = 'postgres'::regrole and 'search_path=public' = any(proconfig)) then
    raise exception 'FIN-FIX-02 privileged boundary mismatch';
  end if;
end $$;
