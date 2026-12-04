-- Exported read-only from production on 2026-12-04T00:05Z. Reference only: do not run against any environment as a migration.
-- INDEXES
CREATE UNIQUE INDEX contact_tags_contact_id_tag_id_key ON public.contact_tags USING btree (contact_id, tag_id);
CREATE UNIQUE INDEX contact_tags_pkey ON public.contact_tags USING btree (id);
CREATE INDEX idx_contact_tags_contact ON public.contact_tags USING btree (contact_id);
CREATE INDEX idx_contact_tags_tag ON public.contact_tags USING btree (tag_id);
CREATE UNIQUE INDEX contacts_pkey ON public.contacts USING btree (id);
CREATE INDEX idx_contacts_account ON public.contacts USING btree (account_id);
CREATE INDEX idx_contacts_account_blocked ON public.contacts USING btree (account_id) WHERE (blocked = true);
CREATE UNIQUE INDEX idx_contacts_account_phone_normalized ON public.contacts USING btree (account_id, phone_normalized) WHERE (phone_normalized <> ''::text);
CREATE UNIQUE INDEX idx_contacts_id_account ON public.contacts USING btree (id, account_id);
CREATE INDEX idx_contacts_phone ON public.contacts USING btree (phone);
CREATE INDEX idx_contacts_user_id ON public.contacts USING btree (user_id);
CREATE UNIQUE INDEX conversation_routing_pkey ON public.conversation_routing USING btree (conversation_id);
CREATE UNIQUE INDEX conversations_id_account_unique ON public.conversations USING btree (id, account_id);
CREATE UNIQUE INDEX conversations_pkey ON public.conversations USING btree (id);
CREATE INDEX idx_conversations_account ON public.conversations USING btree (account_id);
CREATE UNIQUE INDEX idx_conversations_account_contact ON public.conversations USING btree (account_id, contact_id);
CREATE INDEX idx_conversations_contact_id ON public.conversations USING btree (contact_id);
CREATE INDEX idx_conversations_user_id ON public.conversations USING btree (user_id);
CREATE INDEX idx_messages_conversation ON public.messages USING btree (conversation_id);
CREATE UNIQUE INDEX idx_messages_conversation_message_id ON public.messages USING btree (conversation_id, message_id);
CREATE INDEX idx_messages_media_url ON public.messages USING btree (media_url) WHERE (media_url IS NOT NULL);
CREATE INDEX idx_messages_message_id ON public.messages USING btree (message_id);
CREATE INDEX idx_messages_reply_to ON public.messages USING btree (reply_to_message_id) WHERE (reply_to_message_id IS NOT NULL);
CREATE UNIQUE INDEX messages_pkey ON public.messages USING btree (id);
CREATE INDEX order_confirmations_account_phone_digits_confirmed_idx ON public.order_confirmations USING btree (account_id, order_phone_digits(phone), confirmed_at DESC) WHERE (contact_id IS NOT NULL);
CREATE INDEX order_confirmations_contact_idx ON public.order_confirmations USING btree (account_id, contact_id, confirmed_at DESC);
CREATE INDEX order_confirmations_due_idx ON public.order_confirmations USING btree (next_attempt_at) WHERE (delivery_status = ANY (ARRAY['pending'::text, 'sending'::text]));
CREATE UNIQUE INDEX order_confirmations_id_account_unique ON public.order_confirmations USING btree (id, account_id);
CREATE UNIQUE INDEX order_confirmations_pkey ON public.order_confirmations USING btree (id);
CREATE UNIQUE INDEX order_confirmations_request_key ON public.order_confirmations USING btree (account_id, request_key);
CREATE INDEX order_confirmations_seller_user_idx ON public.order_confirmations USING btree (account_id, seller_user_id) WHERE (seller_user_id IS NOT NULL);
CREATE UNIQUE INDEX order_financials_pkey ON public.order_financials USING btree (order_id);
CREATE INDEX order_financials_status_idx ON public.order_financials USING btree (account_id, financial_status);
CREATE INDEX order_logistics_account_status_idx ON public.order_logistics USING btree (account_id, status, updated_at DESC);
CREATE UNIQUE INDEX order_logistics_pkey ON public.order_logistics USING btree (order_id);
CREATE INDEX order_shipments_account_idx ON public.order_shipments USING btree (account_id, tracking_state, logistic_status);
CREATE INDEX order_shipments_destination_idx ON public.order_shipments USING btree (destination_entered_at) WHERE (logistic_status = 'at_destination'::text);
CREATE INDEX order_shipments_due_idx ON public.order_shipments USING btree (next_poll_at) WHERE ((tracking_state = 'active'::text) AND (next_poll_at IS NOT NULL));
CREATE INDEX order_shipments_guide_idx ON public.order_shipments USING btree (account_id, tracking_number, tracking_code);
CREATE UNIQUE INDEX order_shipments_one_per_order ON public.order_shipments USING btree (order_id);
CREATE INDEX order_shipments_pickup_idx ON public.order_shipments USING btree (account_id, pickup_state) WHERE (pickup_state = ANY (ARRAY['alerted_15d'::text, 'abandoned'::text]));
CREATE UNIQUE INDEX order_shipments_pkey ON public.order_shipments USING btree (id);

-- POLICIES
-- contacts.contacts_insert (INSERT, PERMISSIVE, roles {public})
-- using: -
-- with check: is_account_member(account_id, 'agent'::account_role_enum)
-- contacts.contacts_select (SELECT, PERMISSIVE, roles {public})
-- using: is_account_member(account_id)
-- with check: -
-- contacts.contacts_update (UPDATE, PERMISSIVE, roles {public})
-- using: is_account_member(account_id, 'agent'::account_role_enum)
-- with check: -
-- conversation_routing.conversation_routing_select (SELECT, PERMISSIVE, roles {public})
-- using: (is_account_member(account_id) AND conversation_operational_access(account_id, conversation_id))
-- with check: -
-- conversations.conversations_delete (DELETE, PERMISSIVE, roles {public})
-- using: (is_account_member(account_id, 'agent'::account_role_enum) AND conversation_operational_access(account_id, id))
-- with check: -
-- conversations.conversations_insert (INSERT, PERMISSIVE, roles {public})
-- using: -
-- with check: is_account_member(account_id, 'agent'::account_role_enum)
-- conversations.conversations_select (SELECT, PERMISSIVE, roles {public})
-- using: (is_account_member(account_id) AND conversation_operational_access(account_id, id))
-- with check: -
-- conversations.conversations_update (UPDATE, PERMISSIVE, roles {public})
-- using: (is_account_member(account_id, 'agent'::account_role_enum) AND conversation_operational_access(account_id, id))
-- with check: -
-- messages.messages_modify (ALL, PERMISSIVE, roles {public})
-- using: (EXISTS ( SELECT 1 FROM conversations c WHERE ((c.id = messages.conversation_id) AND is_account_member(c.account_id, 'agent'::account_role_enum) AND conversation_operational_access(c.account_id, c.id))))
-- with check: (EXISTS ( SELECT 1 FROM conversations c WHERE ((c.id = messages.conversation_id) AND is_account_member(c.account_id, 'agent'::account_role_enum) AND conversation_operational_access(c.account_id, c.id))))
-- messages.messages_select (SELECT, PERMISSIVE, roles {public})
-- using: (EXISTS ( SELECT 1 FROM conversations c WHERE ((c.id = messages.conversation_id) AND is_account_member(c.account_id) AND conversation_operational_access(c.account_id, c.id))))
-- with check: -
-- order_confirmations.order_confirmations_select (SELECT, PERMISSIVE, roles {public})
-- using: is_account_member(account_id, 'agent'::account_role_enum)
-- with check: -
-- order_financials.order_financials_select (SELECT, PERMISSIVE, roles {public})
-- using: order_payments_summary_access(account_id, ( SELECT o.conversation_id FROM order_confirmations o WHERE ((o.id = order_financials.order_id) AND (o.account_id = order_financials.account_id))))
-- with check: -
-- order_logistics.order_logistics_select (SELECT, PERMISSIVE, roles {public})
-- using: order_logistics_access(account_id)
-- with check: -
-- order_shipments.order_shipments_select (SELECT, PERMISSIVE, roles {public})
-- using: order_shipments_access(account_id)
-- with check: -

-- FUNCTIONS
CREATE OR REPLACE FUNCTION public.conversation_operational_access(p_account_id uuid, p_conversation_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid UUID := auth.uid();
  v_enabled BOOLEAN;
  v_member BOOLEAN;
  v_role public.operational_role_enum;
  v_stage TEXT;
BEGIN
  IF v_uid IS NULL OR p_account_id IS NULL THEN
    RETURN FALSE;
  END IF;

  SELECT COALESCE(s.logistics_mvp_enabled, FALSE), (p.user_id IS NOT NULL), p.operational_role, COALESCE(r.stage, 'commercial')
    INTO v_enabled, v_member, v_role, v_stage
    FROM (SELECT 1) one
    LEFT JOIN order_integration_settings s ON s.account_id = p_account_id
    LEFT JOIN profiles p ON p.user_id = v_uid AND p.account_id = p_account_id
    LEFT JOIN conversation_routing r ON r.conversation_id = p_conversation_id AND r.account_id = p_account_id;

  -- Flag OFF (or no settings row): legacy behaviour; the existing membership terms of the policies decide.
  IF NOT v_enabled THEN
    RETURN TRUE;
  END IF;

  -- Flag ON: a member of THIS account with an operational area (NULL area = no access, owner/admin included).
  IF NOT v_member OR v_role IS NULL THEN
    RETURN FALSE;
  END IF;

  IF v_role = 'supervisor' THEN
    RETURN TRUE;
  END IF;
  IF v_role = 'commercial' THEN
    RETURN v_stage IN ('commercial', 'shared');
  END IF;
  IF v_role = 'logistics' THEN
    RETURN v_stage IN ('logistics', 'shared');
  END IF;
  RETURN FALSE;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.inbox_conversation_order_states(p_account_id uuid, p_conversation_ids uuid[] DEFAULT NULL::uuid[])
 RETURNS TABLE(conversation_id uuid, ui_status text, financial_status text)
 LANGUAGE sql
 STABLE
AS $function$
  select distinct on (x0.conversation_id) x0.conversation_id, st.ui_status, st.financial_status
    from (
      -- Orders with a contact: conversation = the (account_id, contact_id) one. LATERAL + OFFSET 0 keeps it an index lookup per ORDER: a plain
      -- join lets the planner hash the whole conversations table and run the row-level policy on every conversation of the account (about a second on a large account).
      select c.id as conversation_id, oc.id as order_id, oc.confirmed_at, oc.account_id, oc.contact_id
        from public.order_confirmations oc
        cross join lateral (
          select c0.id
            from public.conversations c0
           where c0.account_id = oc.account_id
             and c0.contact_id = oc.contact_id
           offset 0
        ) c
       where oc.account_id = p_account_id and oc.contact_id is not null
      union all
      -- Orders without a contact (exceptional): the conversation recorded on the order, when the caller can see it.
      select c.id, oc.id, oc.confirmed_at, oc.account_id, oc.contact_id
        from public.order_confirmations oc
        join public.conversations c on c.id = oc.conversation_id and c.account_id = oc.account_id
       where oc.account_id = p_account_id and oc.contact_id is null
    ) x0
    cross join lateral (
      select public.order_ui_status(public.order_state_logistics(o.account_id, o.id, l.status), s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) as ui_status,
             f.financial_status
        from public.order_confirmations o
        left join public.order_logistics l on l.order_id = o.id
        left join public.order_shipments s on s.order_id = o.id
        left join public.order_financials f on f.order_id = o.id
       where o.id = x0.order_id
    ) st
   where public.order_logistics_access(p_account_id)
     and (p_conversation_ids is null or x0.conversation_id = any (p_conversation_ids))
   order by x0.conversation_id, (st.ui_status = 'finalized'), x0.confirmed_at desc, x0.order_id desc
$function$
;
CREATE OR REPLACE FUNCTION public.inbox_conversations_by_order_state(p_account_id uuid, p_status text DEFAULT NULL::text, p_financial text DEFAULT NULL::text)
 RETURNS SETOF conversations
 LANGUAGE sql
 STABLE
AS $function$
  select c.*
    from public.conversations c
    join public.inbox_conversation_order_states(p_account_id) s on s.conversation_id = c.id
   where c.account_id = p_account_id
     and (p_status is null or s.ui_status = p_status)
     and (
       p_financial is null
       or (p_financial = 'balance' and s.financial_status in ('unpaid', 'partially_paid'))
       or (p_financial <> 'balance' and s.financial_status = p_financial)
     )
$function$
;
CREATE OR REPLACE FUNCTION public.is_account_member(target_account_id uuid, min_role account_role_enum DEFAULT 'viewer'::account_role_enum)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM profiles p
    WHERE p.user_id = auth.uid()
      AND p.account_id = target_account_id
      AND CASE p.account_role
            WHEN 'owner'  THEN 4
            WHEN 'admin'  THEN 3
            WHEN 'agent'  THEN 2
            WHEN 'viewer' THEN 1
          END
        >=
          CASE min_role
            WHEN 'owner'  THEN 4
            WHEN 'admin'  THEN 3
            WHEN 'agent'  THEN 2
            WHEN 'viewer' THEN 1
          END
  );
$function$
;
CREATE OR REPLACE FUNCTION public.order_logistics_access(p_account_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (
    SELECT 1
      FROM public.profiles p
      JOIN public.order_integration_settings s ON s.account_id = p.account_id AND s.logistics_mvp_enabled
     WHERE p.user_id = auth.uid()
       AND p.account_id = p_account_id
       AND p.operational_role IN ('logistics', 'supervisor')
       AND p.account_role IN ('owner', 'admin', 'agent')
  )
$function$
;
CREATE OR REPLACE FUNCTION public.order_payments_summary_access(p_account_id uuid, p_conversation_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (
    SELECT 1
      FROM public.profiles p
      JOIN public.order_integration_settings s ON s.account_id = p.account_id AND s.logistics_mvp_enabled
      JOIN public.order_payment_settings ps ON ps.account_id = p.account_id AND ps.order_payments_enabled
     WHERE p.user_id = auth.uid()
       AND p.account_id = p_account_id
       AND p.account_role IN ('owner', 'admin', 'agent')
       AND (
         p.operational_role IN ('logistics', 'supervisor')
         OR (p.operational_role = 'commercial' AND p_conversation_id IS NOT NULL AND public.conversation_operational_access(p_account_id, p_conversation_id))
       )
  )
$function$
;
CREATE OR REPLACE FUNCTION public.order_shipments_access(p_account_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT public.order_logistics_access(p_account_id)
     AND COALESCE((SELECT s.shalom_tracking_enabled FROM public.order_shipment_settings s WHERE s.account_id = p_account_id), FALSE)
$function$
;
CREATE OR REPLACE FUNCTION public.order_state_logistics(p_account_id uuid, p_order_id uuid, p_logistics_status text)
 RETURNS text
 LANGUAGE sql
 STABLE
AS $function$
  select case
    when p_logistics_status in ('voucher_validated', 'packing', 'ready_for_dispatch')
      then case when public.order_voucher_notice_sent(p_account_id, p_order_id) then p_logistics_status end
    else p_logistics_status
  end
$function$
;
CREATE OR REPLACE FUNCTION public.order_ui_status(p_logistics_status text, p_shipment_logistic_status text, p_shipment_tracking_state text, p_shipment_error_kind text, p_shipment_error_code text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE PARALLEL SAFE
AS $function$
  select case
    when p_shipment_logistic_status = 'delivered' or p_shipment_tracking_state = 'delivered' then 'finalized'
    when p_shipment_tracking_state = 'requires_attention'
         and p_shipment_error_kind = 'order'
         and p_shipment_error_code in ('not_found', 'order_not_available') then 'not_found'
    when p_shipment_logistic_status = 'at_destination' then 'at_destination'
    when p_shipment_logistic_status = 'in_transit' then 'in_transit'
    when p_logistics_status in ('voucher_validated', 'packing', 'ready_for_dispatch') then 'processed'
    else 'confirmed'
  end
$function$
;
