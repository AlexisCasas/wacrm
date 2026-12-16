-- ROS-02: find a contact by the DNI / foreign resident card the CUSTOMER typed in the chat, without depending on confirmed orders.
-- Additive and OFF: nothing is read or stored for an account without an enabled row in chat_document_search_settings (no row is created here).
-- A detected number is NOT verified: it may belong to the relative who picks the parcel up.

CREATE TABLE IF NOT EXISTS public.chat_document_search_settings (
  account_id uuid PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.contact_chat_documents (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  contact_id uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  conversation_id uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  message_id uuid NOT NULL REFERENCES public.messages(id) ON DELETE CASCADE,
  doc_type text NOT NULL CHECK (doc_type IN ('dni', 'ce')),
  document text NOT NULL CHECK (document ~ '^[0-9]{8,12}$'),
  seen_at timestamptz NOT NULL,
  UNIQUE (message_id, document)
);
CREATE INDEX IF NOT EXISTS contact_chat_documents_lookup_idx ON public.contact_chat_documents (account_id, document, seen_at DESC);
CREATE INDEX IF NOT EXISTS contact_chat_documents_contact_idx ON public.contact_chat_documents (contact_id);
CREATE INDEX IF NOT EXISTS contact_chat_documents_conversation_idx ON public.contact_chat_documents (conversation_id);

-- No policy on purpose: only the SECURITY DEFINER functions below (and service_role) touch these tables.
ALTER TABLE public.chat_document_search_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.contact_chat_documents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.chat_document_search_settings, public.contact_chat_documents FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.chat_document_search_settings, public.contact_chat_documents TO service_role;

-- DNI: 8 digits alone on a line, or shortly after the word DNI. CE: 9-12 digits only after words naming the card, because a loose
-- 9 digit number is normally a mobile phone.
CREATE OR REPLACE FUNCTION public.extract_chat_documents(p_text text)
RETURNS TABLE (doc_type text, document text)
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$
  SELECT 'dni', m[1] FROM regexp_matches(p_text, '^[ \t]*([0-9]{8})[ \t\r.]*$', 'gn') AS m
  UNION
  SELECT 'dni', m[1] FROM regexp_matches(p_text, '(?:\mdni|\md\.n\.i\.?)[^0-9]{0,15}([0-9]{8})(?![0-9])', 'gi') AS m
  UNION
  SELECT 'ce', m[1] FROM regexp_matches(p_text, '(?:\mcarn[eé]t?\M|\mextranjer[ií]a\M|\mc\.e\.|\mce(?=[ \t:#.]*[0-9]))[^0-9]{0,30}([0-9]{9,12})(?![0-9])', 'gi') AS m
$$;

CREATE OR REPLACE FUNCTION public.capture_chat_documents()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
BEGIN
  -- Never allowed to lose the customer message: any failure here is logged and swallowed.
  BEGIN
    INSERT INTO public.contact_chat_documents (account_id, contact_id, conversation_id, message_id, doc_type, document, seen_at)
    SELECT c.account_id, c.contact_id, c.id, NEW.id, d.doc_type, d.document, NEW.created_at
      FROM public.conversations c
      JOIN public.chat_document_search_settings s ON s.account_id = c.account_id AND s.enabled
      CROSS JOIN LATERAL public.extract_chat_documents(NEW.content_text) d
     WHERE c.id = NEW.conversation_id AND c.contact_id IS NOT NULL
    ON CONFLICT (message_id, document) DO NOTHING;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'capture_chat_documents failed: %', SQLSTATE;
  END;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS messages_capture_chat_documents ON public.messages;
CREATE TRIGGER messages_capture_chat_documents
  AFTER INSERT ON public.messages
  FOR EACH ROW
  WHEN (NEW.sender_type = 'customer' AND NEW.content_type = 'text' AND NEW.content_text ~ '[0-9]{8}')
  EXECUTE FUNCTION public.capture_chat_documents();

-- One time historical load, by time window so an operator can run it in small pieces. Repeating a window inserts nothing new.
CREATE OR REPLACE FUNCTION public.backfill_chat_documents(p_account uuid, p_from timestamptz, p_to timestamptz)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE n integer;
BEGIN
  INSERT INTO public.contact_chat_documents (account_id, contact_id, conversation_id, message_id, doc_type, document, seen_at)
  SELECT c.account_id, c.contact_id, c.id, m.id, d.doc_type, d.document, m.created_at
    FROM public.chat_document_search_settings s
    JOIN public.conversations c ON c.account_id = s.account_id AND c.contact_id IS NOT NULL
    JOIN public.messages m ON m.conversation_id = c.id
    CROSS JOIN LATERAL public.extract_chat_documents(m.content_text) d
   WHERE s.account_id = p_account AND s.enabled
     AND m.created_at >= p_from AND m.created_at < p_to
     AND m.sender_type = 'customer' AND m.content_type = 'text' AND m.content_text ~ '[0-9]{8}'
  ON CONFLICT (message_id, document) DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

-- Who may search the chat documents: the account owner, logistics or supervisor, and only where the account has it enabled.
CREATE OR REPLACE FUNCTION public.can_search_chat_documents(p_account uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles p
      JOIN public.chat_document_search_settings s ON s.account_id = p.account_id AND s.enabled
     WHERE p.user_id = auth.uid() AND p.account_id = p_account
       AND (p.account_role::text = 'owner' OR p.operational_role::text IN ('logistics', 'supervisor'))
  )
$$;

CREATE OR REPLACE FUNCTION public.search_chat_documents(p_account uuid, p_document text)
RETURNS TABLE (contact_id uuid, conversation_id uuid)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.can_search_chat_documents(p_account) THEN
    RAISE EXCEPTION 'chat document search not allowed' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT d.contact_id, d.conversation_id FROM public.contact_chat_documents d
     WHERE d.account_id = p_account AND d.document = p_document
     GROUP BY d.contact_id, d.conversation_id
     ORDER BY max(d.seen_at) DESC
     LIMIT 51;
END;
$$;

REVOKE ALL ON FUNCTION public.extract_chat_documents(text), public.capture_chat_documents(), public.backfill_chat_documents(uuid, timestamptz, timestamptz),
  public.can_search_chat_documents(uuid), public.search_chat_documents(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.can_search_chat_documents(uuid), public.search_chat_documents(uuid, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.extract_chat_documents(text), public.backfill_chat_documents(uuid, timestamptz, timestamptz) TO service_role;
