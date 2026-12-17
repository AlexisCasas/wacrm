-- ============================================================
-- FLOW-DUP-01: duplicate a Flow (header + whole node graph) in ONE transaction.
--
-- What is copied : name (as "Copia de <name>", made unique in the account), description, trigger_type, trigger_config,
--                  entry_node_id, fallback_policy, folder_id, and every flow_nodes row (node_key, node_type, config, position).
--                  Edges live inside node.config as node_key references, so the copy needs no id rewriting.
-- What is NOT    : status (the copy is ALWAYS 'draft'), execution_count (0), last_executed_at (NULL), flow_runs, flow_run_events,
--                  flow_durable_waits and every other runtime/conversation/contact row. None of them is read or written here.
-- Subflows       : execute_flow nodes keep pointing at the SAME target flows of the account (the copy is a new caller, never a target;
--                  nothing can point at it until someone edits a node). The copy is a draft, so migration 068/069 guards stay satisfied
--                  and cannot be activated by accident while they apply.
--
-- Security model (same as replace_flow_draft_atomic, migration 067):
--   * SECURITY INVOKER, only service_role may execute it. The API route authenticates the user, enforces the 'agent' role and derives
--     p_account_id / p_user_id from the session; the browser never supplies them. A flow of another account is "not found".
--   * One function call = one transaction: a failure leaves no half-copied flow.
--   * The source flow is locked FOR SHARE: a concurrent replace_flow_draft_atomic (FOR UPDATE) cannot interleave, so the copy is a
--     consistent snapshot of header + nodes. A per-account advisory lock serialises name generation (no duplicate "Copia de X").
--
-- ROLLBACK: supabase/release/flow-dup-01-rollback.sql (drops only the function; copies already made are ordinary draft flows).
-- ============================================================

CREATE OR REPLACE FUNCTION public.duplicate_flow_atomic(
  p_account_id UUID,
  p_user_id UUID,
  p_flow_id UUID
)
RETURNS TABLE (flow_id UUID, flow_name TEXT)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_src public.flows%ROWTYPE;
  v_base TEXT;
  v_name TEXT;
  v_n INTEGER := 1;
  v_new UUID;
BEGIN
  IF p_account_id IS NULL OR p_user_id IS NULL OR p_flow_id IS NULL THEN
    RAISE EXCEPTION 'invalid flow duplicate request' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_src FROM public.flows f WHERE f.id = p_flow_id AND f.account_id = p_account_id FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'flow not found' USING ERRCODE = 'P0002';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('flow_duplicate:' || p_account_id::text, 0));

  v_base := 'Copia de ' || v_src.name;
  v_name := v_base;
  WHILE EXISTS (SELECT 1 FROM public.flows f WHERE f.account_id = p_account_id AND lower(btrim(f.name)) = lower(btrim(v_name))) LOOP
    v_n := v_n + 1;
    v_name := v_base || ' (' || v_n || ')';
  END LOOP;

  INSERT INTO public.flows (user_id, account_id, name, description, status, trigger_type, trigger_config, entry_node_id, fallback_policy, folder_id)
  VALUES (p_user_id, p_account_id, v_name, v_src.description, 'draft', v_src.trigger_type, v_src.trigger_config, v_src.entry_node_id, v_src.fallback_policy, v_src.folder_id)
  RETURNING id INTO v_new;

  INSERT INTO public.flow_nodes (flow_id, node_key, node_type, config, position_x, position_y)
  SELECT v_new, n.node_key, n.node_type, n.config, n.position_x, n.position_y
    FROM public.flow_nodes n
   WHERE n.flow_id = v_src.id;

  RETURN QUERY SELECT v_new, v_name;
END;
$$;

REVOKE ALL ON FUNCTION public.duplicate_flow_atomic(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.duplicate_flow_atomic(UUID, UUID, UUID) TO service_role;
