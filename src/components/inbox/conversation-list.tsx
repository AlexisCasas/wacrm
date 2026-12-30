"use client";

import { normalizeOrderDocumentSearch } from "@/lib/orders/document-search";
import { contactLabel } from "@/lib/contacts/display";
import {
  MAX_ORDER_MATCH_CONTACTS,
  matchesInboxSearch,
  orderPhoneCandidates,
  orderPhoneSearchWindows,
  pickOrderContactIds,
  planInboxSearch,
} from "@/lib/inbox/search-query";
import { useState, useEffect, useCallback, useMemo, useRef } from "react";
import { createClient } from "@/lib/supabase/client";
import {
  INBOX_CONVERSATION_SELECT,
  matchesContactFilters,
  needsHumanAttention,
  normalizeConversations,
} from "@/lib/inbox/conversations";
import { sortConversationsByActivity } from "@/lib/inbox/conversation-activity";
import { cn } from "@/lib/utils";
import type { Conversation, ConversationStatus, Tag } from "@/types";
import { Search, ChevronDown, X, Hand } from "lucide-react";
import { formatDistanceToNow } from "date-fns";
import { useTranslations } from "next-intl";
import { useDateFnsLocale } from "@/lib/date-locale";
import { Input } from "@/components/ui/input";
import { Button } from "@/components/ui/button";
import {
  DropdownMenu,
  DropdownMenuCheckboxItem,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { ScrollArea } from "@/components/ui/scroll-area";
import { KeepListPosition } from "./keep-list-position";
import { useDebouncedValue } from "@/hooks/use-debounced-value";
import { startSearchTimer } from "@/lib/perf/search-timing";
import {
  canSeeOrderStates,
  chipMatchesFilters,
  fetchOrderChips,
  orderFilterRpcArgs,
  orderFiltersActive,
  type OrderChip,
  type OrderFinancialFilter,
  type OrderStateFilter,
} from "@/lib/inbox/order-state-lookup";
import {
  FINANCIAL_FILTERS,
  FINANCIAL_TONE,
  ORDER_STATES,
  ORDER_STATE_TONE,
} from "@/lib/orders/order-state";
import { LOGISTICS_CHANGED_EVENT } from "@/components/orders/logistics/api";
import { SHIPMENT_CHANGED_EVENT } from "@/components/orders/shalom/api";
import { PAYMENTS_CHANGED_EVENT } from "@/components/orders/payments/api";
import { isPaymentPendingActive } from "@/lib/inbox/payment-pending";
import { isSystemTag } from "@/lib/tags/system";
import { useInboxAssignees } from "@/hooks/use-inbox-assignees";

interface ConversationListProps {
  accountId: string | null;
  activeConversationId: string | null;
  onSelect: (conversation: Conversation) => void;
  conversations: Conversation[];
  onConversationsLoaded: (conversations: Conversation[]) => void;
  /**
   * Increment to force the fetch effect below to refire. The parent
   * bumps this on realtime reconnect / tab visibility → visible so the
   * list catches up on any events sent while the WS was disconnected
   * or the tab was throttled. Optional so existing callers keep working.
   */
  resyncToken?: number;
  /**
   * Increment ONLY when a new tag DEFINITION is created elsewhere
   * (ContactSidebar's "create tag" flow) — never on assigning/removing
   * an existing tag, and never on `resyncToken` — to refetch just the
   * tag catalog below without touching `conversations`. A brand-new
   * tag must appear in the filter dropdown immediately, without
   * waiting for a reconnect/visibility resync. Optional so existing
   * callers keep working (defaults to a stable 0 — fetch once).
   */
  tagCatalogVersion?: number;
  /** Operational role from the parent Inbox auth context; absent in isolated tests. */
  operationalRole?: "commercial" | "logistics" | "supervisor" | null;
  /** profiles.account_role of the caller: owner/admin also see the payment-pending badge (union with the operational role). */
  accountRole?: "owner" | "admin" | "agent" | "viewer" | null;
}



type InboxFilter = ConversationStatus | "all" | "unread" | "needs_human" | "payment_pending";

// Wait for the user to pause typing before hitting the database: a 10-digit
// phone number used to fire ten searches (SEARCH-01).
const SEARCH_DEBOUNCE_MS = 300;
// Assignee filter values besides a member id.
const ALL_ASSIGNEES = "all";
const UNASSIGNED = "unassigned";
// Ids per `.in("id", ...)` request of the payment-pending filter: keeps the URL short.
const PAYMENT_PENDING_ID_CHUNK = 100;

export function ConversationList({
  accountId,
  activeConversationId,
  onSelect,
  conversations,
  onConversationsLoaded,
  resyncToken = 0,
  tagCatalogVersion = 0,
  operationalRole = null,
  accountRole = null,
}: ConversationListProps) {
  const t = useTranslations("Inbox.conversationList");
  const canViewPaymentPending = operationalRole === "commercial" || operationalRole === "supervisor" || accountRole === "owner" || accountRole === "admin";
  const [paymentPendingByConversation, setPaymentPendingByConversation] = useState<ReadonlyMap<string, string>>(new Map());
  const [paymentClock, setPaymentClock] = useState(() => Date.now());
  // The "Pago pendiente" filter must tell "no pending chats" apart from "markers not read yet / unreadable".
  const [paymentMarkersStatus, setPaymentMarkersStatus] = useState<"loading" | "ready" | "error">("loading");
  const [paymentRetryToken, setPaymentRetryToken] = useState(0);

  // One tenant-scoped read, not one query per chat. RLS also restricts operational roles.
  useEffect(() => {
    if (!accountId || !canViewPaymentPending) {
      setPaymentPendingByConversation(new Map());
      return;
    }
    let cancelled = false;
    const load = async () => {
      const now = new Date().toISOString();
      // Paginate: PostgREST commonly caps one response at 1,000 rows.
      // A commercial filter must not silently exclude pending chats beyond that cap.
      const markers = new Map<string, string>();
      const pageSize = 1000;
      for (let offset = 0; ; offset += pageSize) {
        const { data, error } = await createClient().from("commercial_payment_pending")
          .select("conversation_id, expires_at").eq("account_id", accountId)
          .gt("expires_at", now).order("conversation_id")
          .range(offset, offset + pageSize - 1);
        if (cancelled) return;
        if (error) {
          setPaymentPendingByConversation(new Map());
          setPaymentMarkersStatus("error");
          return;
        }
        for (const entry of data ?? []) markers.set(entry.conversation_id, entry.expires_at);
        if ((data?.length ?? 0) < pageSize) break;
      }
      setPaymentPendingByConversation(markers);
      setPaymentMarkersStatus("ready");
    };
    void load();
    const polling = setInterval(() => { void load(); }, 30000);
    return () => { cancelled = true; clearInterval(polling); };
  }, [accountId, canViewPaymentPending, resyncToken, paymentRetryToken]);
  useEffect(() => {
    if (!canViewPaymentPending) return;
    const ticker = setInterval(() => setPaymentClock(Date.now()), 5000);
    return () => clearInterval(ticker);
  }, [canViewPaymentPending]);
  
  const FILTER_OPTIONS: { label: string; value: InboxFilter }[] = useMemo(() => [
    { label: t("filterAll"), value: "all" },
    { label: t("filterUnread"), value: "unread" },
    { label: t("filterNeedsHuman"), value: "needs_human" },
    { label: t("filterOpen"), value: "open" },
    { label: t("filterPending"), value: "pending" },
    { label: t("filterClosed"), value: "closed" },
    // Same audience as the row badge; anyone else cannot read the markers at all.
    ...(canViewPaymentPending ? [{ label: t("filterPaymentPending"), value: "payment_pending" as const }] : []),
  ], [t, canViewPaymentPending]);

  const [search, setSearch] = useState("");
  // DNI lookup is deliberately separate from global conversation/message search.
  const [searchMode, setSearchMode] = useState<"conversations" | "dni">("conversations");
  const [dniInput, setDniInput] = useState("");
  const [submittedDni, setSubmittedDni] = useState("");
  const [dniOrdersFound, setDniOrdersFound] = useState(0);
  const [dniTruncated, setDniTruncated] = useState(false);
  const [chatFound, setChatFound] = useState<number | null>(null);
  // ROS-02: the owner gets the same option where the database says chat documents are enabled for the account.
  const [ownerChatDocs, setOwnerChatDocs] = useState<string | null>(null);
  useEffect(() => {
    if (accountRole !== "owner" || !accountId) return;
    let stale = false;
    void (async () => {
      try {
        const { data } = await createClient().rpc("can_search_chat_documents", { p_account: accountId });
        if (!stale && data === true) setOwnerChatDocs(accountId);
      } catch {
        // No option is offered when availability cannot be read.
      }
    })();
    return () => { stale = true; };
  }, [accountId, accountRole]);
  // Confirmed-order DNI access belongs to logistics / supervisor; chat documents add the owner of an enabled account.
  const canSearchConfirmedDni = operationalRole === "logistics" || operationalRole === "supervisor" || (accountRole === "owner" && ownerChatDocs === accountId && !!accountId);
  // The term the database search and the in-memory filter actually use.
  const appliedSearch = useDebouncedValue(search, SEARCH_DEBOUNCE_MS);
  const [filter, setFilter] = useState<InboxFilter>("all");
  const [loading, setLoading] = useState(true);
  // A failed load/search is shown (with a retry) instead of silently keeping
  // the previous list. `retryToken` re-runs the fetch effect on demand.
  const [loadError, setLoadError] = useState(false);
  const [lastSuccessfulQuery, setLastSuccessfulQuery] = useState<string | null>(null);
  const [retryToken, setRetryToken] = useState(0);
  // FIX 02: conversations found ONLY through the phone of an order (BSUID
  // contacts have no phone of their own), and whether more matches exist
  // than were expanded. Both are per-search results.
  const [orderOnlyIds, setOrderOnlyIds] = useState<ReadonlySet<string>>(new Set());
  const [orderTruncated, setOrderTruncated] = useState(false);
  // Contact-based filters (issue #272). Tags use OR logic (a conversation
  // matches if its contact carries any selected tag), consistent with
  // Broadcast audience filtering. Company is an exact match on the field.
  const [tags, setTags] = useState<Tag[]>([]);
  const [selectedTagIds, setSelectedTagIds] = useState<string[]>([]);
  const [selectedCompany, setSelectedCompany] = useState<string | null>(null);
  // Logistics state ("Estado") and Cobranza filters + chips. Only offered to users who work the logistics stage (checked by the database).
  // The conversation SET is resolved server-side (inbox_conversations_by_order_state) so a match can never be hidden outside the loaded page.
  const [orderFiltersEnabled, setOrderFiltersEnabled] = useState(false);
  const [stateFilter, setStateFilter] = useState<OrderStateFilter>("all");
  const [financialFilter, setFinancialFilter] = useState<OrderFinancialFilter>("all");
  const [chipSnapshot, setChipSnapshot] = useState<{ accountId: string | null; chips: ReadonlyMap<string, OrderChip> }>({ accountId: null, chips: new Map() });
  const chips = useMemo(() => orderFiltersEnabled && chipSnapshot.accountId === accountId ? chipSnapshot.chips : new Map<string, OrderChip>(), [accountId, orderFiltersEnabled, chipSnapshot]);
  // Bumped by successful list reloads and logistics / Shalom / payment events: chips are re-read in one batch.
  const [orderStateVersion, setOrderStateVersion] = useState(0);
  // Conversations the server returned for the active filters (anything else in the list came from realtime and must prove its chip).
  const [serverMatchedIds, setServerMatchedIds] = useState<ReadonlySet<string>>(new Set());
  const filtersActive = orderFiltersEnabled && orderFiltersActive(stateFilter, financialFilter);
  const filtersActiveRef = useRef(false);
  useEffect(() => {
    filtersActiveRef.current = filtersActive;
  });
  // Who owns each chat. Logistics gets neither the filter nor the label.
  const showAssignees = operationalRole !== "logistics";
  const roster = useInboxAssignees(showAssignees ? accountId : null);
  const assigneeNames = useMemo(() => new Map(roster.map((m) => [m.user_id, m.full_name ?? ""])), [roster]);
  const [chosenAssignee, setChosenAssignee] = useState<string>(ALL_ASSIGNEES);
  const assignee = showAssignees ? chosenAssignee : ALL_ASSIGNEES;
  const unassignedOnly = assignee === UNASSIGNED;
  const assigneeLabel = assignee === ALL_ASSIGNEES ? t("bySeller") : unassignedOnly ? t("unassigned") : assigneeNames.get(assignee) || t("bySeller");
  // Chats that reached the list through realtime may be in the logistics stage, which "unassigned" leaves out.
  const [logisticsIds, setLogisticsIds] = useState<ReadonlySet<string>>(new Set());
  // "Pago pendiente": the SAME markers and expiry rule as the row badge, nothing else.
  const paymentFilterActive = filter === "payment_pending" && canViewPaymentPending;
  // A string key so the 5 s clock and the 30 s poll only propagate when the set really changes.
  const activePaymentKey = useMemo(
    () => Array.from(paymentPendingByConversation.keys())
      .filter((id) => isPaymentPendingActive(paymentPendingByConversation.get(id), paymentClock))
      .join(","),
    [paymentPendingByConversation, paymentClock],
  );
  const activePaymentIds = useMemo(() => (activePaymentKey ? activePaymentKey.split(",") : []), [activePaymentKey]);
  // Read by the fetch effect without making every marker poll / clock tick refetch the list.
  const activePaymentIdsRef = useRef<string[]>([]);
  useEffect(() => {
    activePaymentIdsRef.current = activePaymentIds;
  }, [activePaymentIds]);
  // Search and DNI already read every match, so only the plain list needs its own load by marker ids.
  const paymentListMode = paymentFilterActive && searchMode === "conversations" && !appliedSearch.trim();
  // Ids the last payment-pending load asked for; null while that load is not in use.
  const requestedPaymentIdsRef = useRef<ReadonlySet<string> | null>(null);
  const [paymentListVersion, setPaymentListVersion] = useState(0);
  // A previous result is only safe to display on failure of the identical server query.
  // "Ofertar" / "Abandono" can sit on chats far older than the first page: ask for their chats instead of filtering what happens to be loaded.
  const systemTagKey = searchMode === "conversations" && !appliedSearch.trim()
    ? selectedTagIds.filter((id) => tags.some((tag) => tag.id === id && isSystemTag(tag))).sort().join(",")
    : "";
  const hasOrdinaryTag = selectedTagIds.some((id) => !tags.some((tag) => tag.id === id && isSystemTag(tag)));
  const queryKey = JSON.stringify([accountId, appliedSearch, filtersActive, stateFilter, financialFilter, searchMode, submittedDni, canSearchConfirmedDni, paymentListMode, paymentListVersion, systemTagKey, systemTagKey !== "" && hasOrdinaryTag, assignee]);
  // Only a marker for a chat we never asked for needs a new load; removed / expired ones are simply filtered out.
  useEffect(() => {
    const requested = requestedPaymentIdsRef.current;
    if (!paymentListMode || !requested) return;
    if (activePaymentIds.some((id) => !requested.has(id))) setPaymentListVersion((v) => v + 1);
  }, [paymentListMode, activePaymentIds]);
  // Keep the latest callback in a ref so the fetch effect below can
  // have a stable, empty-dep identity. Previously the fetch useCallback
  // depended on `onConversationsLoaded`, which depends on the parent's
  // `deepLinkConvId` — so every URL change (including one the parent
  // triggered via router.replace after a click) caused a fresh
  // conversations fetch. That extra refetch was the trigger for the
  // deep-link auto-select running a second time and wiping the active
  // thread's messages.
  // Mutation lives in an effect (not render) per React 19's refs rule;
  // the fetch runs once on mount so it's fine to read the slightly
  // older value — the very next render updates the ref for any
  // subsequent async completion.
  const onConversationsLoadedRef = useRef(onConversationsLoaded);
  useEffect(() => {
    onConversationsLoadedRef.current = onConversationsLoaded;
  });

  useEffect(() => {
    // Do not issue a broad fallback query while tenancy is still resolving.
    if (!accountId) return;

    const supabase = createClient();
    let cancelled = false;
    // Cancels this run's in-flight requests when a newer search/resync
    // supersedes it (or the list unmounts), instead of letting the server
    // keep working on a result nobody will read.
    const controller = new AbortController();

    (async () => {
      const term = appliedSearch.trim();
      const finishTimer = startSearchTimer("inbox", term.length);
      let requests = 0;
      const serverFilters = filtersActive;
      // A transport can finish after abort. Never start another page, RPC
      // window or fallback from a superseded/failed run.
      const ensureActive = () => {
        if (controller.signal.aborted) throw new Error("Inbox search cancelled");
      };
      const baseQuery = () => {
        ensureActive();
        // With Estado / Cobranza active the rows come from the read-model function (same row type as `conversations`, SECURITY INVOKER), so the
        // embed, the blocked filter, the ordering, the paging and every search branch below apply unchanged on top of it.
        const source = serverFilters
          ? supabase.rpc("inbox_conversations_by_order_state", orderFilterRpcArgs(accountId, stateFilter, financialFilter))
          : unassignedOnly
            ? supabase.rpc("inbox_unassigned_conversations", { p_account: accountId })
            : supabase.from("conversations");
        const query = source
          .select(INBOX_CONVERSATION_SELECT)
          .eq("contact.blocked", false)
          .eq("account_id", accountId);
        // The assignee narrows every branch below (list, search, document, tags) in the database, not the loaded page.
        if (unassignedOnly) {
          if (serverFilters) query.is("assigned_agent_id", null);
        } else if (assignee !== ALL_ASSIGNEES) {
          query.eq("assigned_agent_id", assignee);
        }
        return query
          .order("last_message_at", { ascending: false })
          .order("id", { ascending: true })
          .abortSignal(controller.signal);
      };

      type InboxRows = Parameters<typeof normalizeConversations>[0];
      type InboxQueryError = {
        message: string;
        details?: string | null;
        hint?: string | null;
        code?: string | null;
      };
      let data: InboxRows | null = null;
      let error: InboxQueryError | null = null;
      let orderOnly: ReadonlySet<string> = new Set();
      let truncated = false;
      requestedPaymentIdsRef.current = null;

      // PostgREST caps an un-ranged response (commonly at 1,000 rows).
      // Search in the database instead of filtering the already-capped
      // Inbox load, and page each branch so a matching conversation cannot
      // disappear merely because it falls after that cap.
      const PAGE_SIZE = 1_000;
      // Supabase errors are plain objects: keep every field, or the code (e.g. 57014) is lost from the log.
      const toQueryError = (value: unknown): InboxQueryError => {
        const failure = value as Partial<InboxQueryError> | null;
        return {
          message: failure?.message ?? "Failed to load conversations",
          details: failure?.details,
          hint: failure?.hint,
          code: failure?.code,
        };
      };
      const fetchAll = async (query: ReturnType<typeof baseQuery>) => {
        const rows: InboxRows = [];
        for (let from = 0; ; from += PAGE_SIZE) {
          ensureActive();
          requests++;
          const { data: page, error: pageError } = await query.range(
            from,
            from + PAGE_SIZE - 1,
          );
          ensureActive();
          if (pageError) throw pageError;
          rows.push(...(page ?? []));
          if ((page?.length ?? 0) < PAGE_SIZE) return rows;
        }
      };

      if (searchMode === "dni") {
        // Never scan all messages for a document identifier, or query on every keystroke.
        if (!canSearchConfirmedDni || normalizeOrderDocumentSearch(submittedDni) === null) {
          data = [] as InboxRows;
          setDniOrdersFound(0);
          setChatFound(null);
          setDniTruncated(false);
        } else {
          try {
            requests++;
            const response = await fetch("/api/inbox/confirmed-dni-search", {
              method: "POST",
              credentials: "same-origin",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({ dni: submittedDni }),
              signal: controller.signal,
              cache: "no-store",
            });
            ensureActive();
            if (!response.ok) throw new Error("DNI lookup unavailable");
            const matched = await response.json() as {
              contact_ids: string[]; conversation_ids: string[];
              orders_found: number; truncated: boolean; chat_found?: number;
            };
            ensureActive();
            const unique = new Map<string, InboxRows[number]>();
            const contactIds = matched.contact_ids.slice(0, 50);
            const conversationIds = matched.conversation_ids.slice(0, 50);
            if (contactIds.length > 0) {
              for (const row of await fetchAll(baseQuery().in("contact_id", contactIds))) unique.set(row.id, row);
            }
            if (conversationIds.length > 0) {
              for (const row of await fetchAll(baseQuery().in("id", conversationIds))) unique.set(row.id, row);
            }
            data = Array.from(unique.values());
            orderOnly = new Set(data.map((row) => row.id));
            setDniOrdersFound(matched.orders_found);
            setChatFound(matched.chat_found ?? null);
            setDniTruncated(matched.truncated);
          } catch (lookupError) {
            error = { message: lookupError instanceof Error ? lookupError.message : "DNI lookup failed" };
          }
        }
      } else if (paymentListMode) {
        // Ask for the marked chats by primary key, so one older than the first page of the Inbox is never hidden.
        // Estado / Cobranza (when active) and RLS still apply through baseQuery().
        const ids = activePaymentIdsRef.current;
        requestedPaymentIdsRef.current = new Set(ids);
        try {
          const rows: InboxRows = [];
          for (let i = 0; i < ids.length; i += PAYMENT_PENDING_ID_CHUNK) {
            rows.push(...await fetchAll(baseQuery().in("id", ids.slice(i, i + PAYMENT_PENDING_ID_CHUNK))));
          }
          data = rows;
        } catch (filterError) {
          error = toQueryError(filterError);
        }
      } else if (!term && serverFilters) {
        // Estado / Cobranza without a search: the matching set (at most one chat per confirmed order) is read completely, not just the first page.
        try {
          data = await fetchAll(baseQuery());
        } catch (filterError) {
          error = toQueryError(filterError);
        }
      } else if (!term && systemTagKey) {
        try {
          const contactIds = new Set<string>();
          for (let from = 0; ; from += 1000) {
            ensureActive();
            const page = await supabase.from("contact_tags").select("contact_id").in("tag_id", systemTagKey.split(","))
              .order("contact_id").range(from, from + 999).abortSignal(controller.signal);
            if (page.error) throw page.error;
            for (const row of (page.data ?? []) as Array<{ contact_id: string }>) contactIds.add(row.contact_id);
            if ((page.data?.length ?? 0) < 1000) break;
          }
          const unique = new Map<string, InboxRows[number]>();
          // An ordinary tag selected next to it keeps behaving as before: it filters the first page of the Inbox.
          if (hasOrdinaryTag) {
            const first = await baseQuery();
            if (first.error) throw first.error;
            for (const row of (first.data ?? []) as InboxRows) unique.set(row.id, row);
          }
          const ids = Array.from(contactIds);
          for (let i = 0; i < ids.length; i += PAYMENT_PENDING_ID_CHUNK) {
            for (const row of await fetchAll(baseQuery().in("contact_id", ids.slice(i, i + PAYMENT_PENDING_ID_CHUNK)))) unique.set(row.id, row);
          }
          data = Array.from(unique.values()).sort((a, b) => (b.last_message_at ?? "").localeCompare(a.last_message_at ?? ""));
        } catch (filterError) {
          error = toQueryError(filterError);
        }
      } else if (!term) {
        requests++;
        ({ data, error } = await baseQuery());
      } else {
        // The plan normalizes phones (+51, spaces, dashes, parentheses) and
        // escapes every PostgREST/LIKE special character in the term.
        const plan = planInboxSearch(term);
        try {
          // PostgREST cannot OR predicates from an embedded table and the
          // parent table in one expression. Keep the pre-existing criteria
          // by querying each side and de-duplicating conversations below.
          // FIX 02: a BSUID-only contact has no phone, but its orders do.
          // Only for a COMPLETE number: order -> contact_id -> conversation
          // (never order.conversation_id, which can be stale). RLS applies to
          // both tables as the signed-in user; a failure here fails the whole
          // search (no partial result is shown as definitive).
          const ORDER_PAGE = MAX_ORDER_MATCH_CONTACTS + 1;
          const orderPhones = orderPhoneCandidates(plan);
          const missingRpc = (value: unknown) => {
            const e = value as { code?: string | null; message?: string | null };
            return e?.code === "PGRST202" || e?.code === "42883" || /function .* does not exist/i.test(e?.message ?? "");
          };

          const conversationsForContactIds = async (ids: string[]) => {
            if (ids.length === 0) return [] as InboxRows;
            return fetchAll(baseQuery().in("contact_id", ids.slice(0, MAX_ORDER_MATCH_CONTACTS)));
          };

          const fetchExactContactMatches = async (): Promise<InboxRows | null> => {
            ensureActive();
            if (orderPhones.length === 0) return [] as InboxRows;
            requests++;
            const { data: ids, error: idsError } = await supabase
              .rpc("search_contact_ids_by_phone", {
                p_account: accountId,
                p_phones: orderPhones,
                p_limit: ORDER_PAGE,
              })
              .abortSignal(controller.signal);
            ensureActive();
            if (idsError) {
              if (missingRpc(idsError)) return null;
              throw idsError;
            }
            const contactIds = Array.from(new Set(
              ((ids ?? []) as { contact_id: string | null }[])
                .map((row) => row.contact_id)
                .filter((id): id is string => !!id),
            ));
            return conversationsForContactIds(contactIds);
          };

          const fetchOrderMatches = async (): Promise<{ rows: InboxRows; truncated: boolean } | null> => {
            if (orderPhones.length === 0) return { rows: [] as InboxRows, truncated: false };
            for (const window of orderPhoneSearchWindows()) {
              ensureActive();
              requests++;
              const { data: orders, error: orderError } = await supabase
                .rpc("search_order_contacts_by_phone_window", {
                  p_account: accountId,
                  p_phones: orderPhones,
                  p_after: window.after,
                  p_before: window.before,
                  p_limit: ORDER_PAGE,
                })
                .abortSignal(controller.signal);
              ensureActive();
              if (orderError) {
                if (missingRpc(orderError)) return null;
                throw orderError;
              }
              const picked = pickOrderContactIds(
                (orders ?? []) as { contact_id: string | null }[],
                ORDER_PAGE,
              );
              if (picked.contactIds.length === 0) continue;
              return {
                rows: await conversationsForContactIds(picked.contactIds),
                truncated: picked.truncated,
              };
            }
            return { rows: [] as InboxRows, truncated: false };
          };

          // For a complete phone, resolve the cheap indexed paths FIRST.
          // A timeout in broad ILIKE branches must never discard an exact
          // contact/order match that was already available.
          if (orderPhones.length > 0) {
            const exactContacts = await fetchExactContactMatches();
            if (exactContacts && exactContacts.length > 0) {
              data = exactContacts;
            } else {
              const exactOrders = await fetchOrderMatches();
              if (exactOrders && exactOrders.rows.length > 0) {
                data = exactOrders.rows;
                orderOnly = new Set(exactOrders.rows.map((row) => row.id));
                truncated = exactOrders.truncated;
              }
            }
          }

          // Free text/fragments, or a complete phone with no exact match,
          // retain the historical broad search as a final fallback.
          if (data === null) {
            ensureActive();
            // 02B2: a tenant predicate on the embedded contact avoids evaluating
            // membership for unrelated tenants. Leave short terms and the message
            // branch unchanged: the benchmark did not demonstrate a benefit there.
            const contactQuery = baseQuery();
            if (Array.from(term).length >= 3) contactQuery.eq("contact.account_id", accountId);
            const [contactMatches, messageMatches] = await Promise.all([
              fetchAll(
                contactQuery.or(plan.contactOrFilter, {
                  referencedTable: "contact",
                }),
              ),
              fetchAll(baseQuery().ilike("last_message_text", plan.likePattern)),
            ]);
            const unique = new Map<string, (typeof contactMatches)[number]>();
            for (const conversation of [...contactMatches, ...messageMatches]) {
              unique.set(conversation.id, conversation);
            }
            data = Array.from(unique.values());
          }
        } catch (searchError) {
          // Promise.all rejects as soon as either branch fails. Abort the
          // sibling as well; preserve the original error for retry/UI.
          controller.abort();
          const failure = searchError as Partial<InboxQueryError> | null;
          error = {
            message: failure?.message ?? "Failed to search conversations",
            details: failure?.details,
            hint: failure?.hint,
            code: failure?.code,
          };
        }
      }

      if (cancelled) {
        finishTimer({ requests, aborted: true });
        return;
      }

      if (error) {
        finishTimer({ requests, failed: true });
        // Supabase errors have non-enumerable properties — log fields explicitly
        console.error("Failed to fetch conversations:", {
          message: error.message,
          details: error.details,
          hint: error.hint,
          code: error.code,
        });
        setLoadError(true);
        setLoading(false);
        return;
      }

      finishTimer({ requests, rows: data?.length ?? 0 });
      setLoadError(false);
      setLastSuccessfulQuery(queryKey);
      setOrderOnlyIds(orderOnly);
      setOrderTruncated(truncated);
      setServerMatchedIds(serverFilters || unassignedOnly ? new Set((data ?? []).map((row) => row.id)) : new Set());
      // A completed server reload creates a fresh chip snapshot, including remote cron changes.
      // Keep the last same-account snapshot visible until the replacement succeeds.
      setOrderStateVersion((v) => v + 1);
      onConversationsLoadedRef.current(
        sortConversationsByActivity(normalizeConversations(data ?? [])),
      );
      setLoading(false);
    })();

    return () => {
      cancelled = true;
      controller.abort();
    };
    // `resyncToken` is included so the parent can force a refetch when
    // the realtime channel reconnects or the tab regains focus — catches
    // up on any events sent while the WS was disconnected or throttled.
  }, [accountId, resyncToken, appliedSearch, retryToken, filtersActive, stateFilter, financialFilter, searchMode, submittedDni, canSearchConfirmedDni, paymentListMode, paymentListVersion, systemTagKey, hasOrdinaryTag, queryKey, assignee, unassignedOnly]);

  useEffect(() => {
    if (!accountId || !unassignedOnly) return;
    // The unassigned query already left the logistics stage out; only later arrivals need the check.
    const ids = conversations
      .filter((c) => !c.assigned_agent_id && (filtersActive || !serverMatchedIds.has(c.id)))
      .map((c) => c.id)
      .slice(0, PAYMENT_PENDING_ID_CHUNK);
    if (ids.length === 0) return;
    let cancelled = false;
    void (async () => {
      const { data } = await createClient().from("conversation_routing")
        .select("conversation_id").eq("account_id", accountId).eq("stage", "logistics").in("conversation_id", ids);
      if (!cancelled && data) setLogisticsIds(new Set((data as { conversation_id: string }[]).map((r) => r.conversation_id)));
    })();
    return () => { cancelled = true; };
  }, [accountId, unassignedOnly, filtersActive, conversations, serverMatchedIds]);

  // Does this user work the logistics stage? Decided by the database (order_logistics_access); anyone else never sees the filters or the chips.
  useEffect(() => {
    if (!accountId) return;
    const supabase = createClient();
    const controller = new AbortController();
    (async () => {
      const allowed = await canSeeOrderStates(supabase, accountId, controller.signal).catch(() => false);
      if (!controller.signal.aborted) setOrderFiltersEnabled(allowed);
    })();
    return () => controller.abort();
  }, [accountId]);

  // Chips: ONE batched read for the loaded conversations (never one per row). New conversations (realtime / paging) are looked up
  // incrementally; successful list reloads and logistics / Shalom / payment events refresh the snapshot. No polling.
  const chipsRequestedRef = useRef<{ accountId: string | null; version: number; ids: Set<string> }>({ accountId: null, version: -1, ids: new Set() });
  // At most one chip read at a time. A list change (realtime) must not cancel it: the database keeps working on an abandoned
  // request, so restarting on every change piles up load. Only a new account or snapshot version supersedes it.
  const chipsInFlightRef = useRef<{ accountId: string; version: number; controller: AbortController; timer?: ReturnType<typeof setTimeout> } | null>(null);
  // Bumped when a read succeeds, to pick up the conversations that arrived while it was running.
  const [chipsSettled, setChipsSettled] = useState(0);
  const chipConversationsRef = useRef(conversations);
  const cancelChipsRead = useCallback(() => {
    clearTimeout(chipsInFlightRef.current?.timer);
    chipsInFlightRef.current?.controller.abort();
    chipsInFlightRef.current = null;
  }, []);
  useEffect(() => cancelChipsRead, [cancelChipsRead]);
  useEffect(() => {
    chipConversationsRef.current = conversations;
    if (!accountId || !orderFiltersEnabled) {
      cancelChipsRead();
      setChipSnapshot((prev) => prev.accountId === null && prev.chips.size === 0 ? prev : { accountId: null, chips: new Map() });
      chipsRequestedRef.current = { accountId: null, version: -1, ids: new Set() };
      return;
    }
    const inFlight = chipsInFlightRef.current;
    if (inFlight && inFlight.accountId === accountId && inFlight.version === orderStateVersion) return;
    cancelChipsRead();
    const currentSnapshot = chipsRequestedRef.current.accountId === accountId && chipsRequestedRef.current.version === orderStateVersion;
    const unrequested = (list: Conversation[]) =>
      list.map((c) => c.id).filter((id) => !currentSnapshot || !chipsRequestedRef.current.ids.has(id));
    if (unrequested(conversations).length === 0 && currentSnapshot) return;
    const controller = new AbortController();
    const read: NonNullable<typeof chipsInFlightRef.current> = { accountId, version: orderStateVersion, controller };
    chipsInFlightRef.current = read;
    read.timer = setTimeout(async () => {
      const fullRefresh = !currentSnapshot;
      const ids = unrequested(chipConversationsRef.current);
      try {
        const found = await fetchOrderChips(createClient(), accountId, ids, controller.signal);
        if (controller.signal.aborted) return;
        const done = fullRefresh ? new Set<string>() : chipsRequestedRef.current.ids;
        for (const id of ids) done.add(id);
        chipsRequestedRef.current = { accountId, version: orderStateVersion, ids: done };
        setChipSnapshot((prev) => {
          const next = fullRefresh || prev.accountId !== accountId ? new Map<string, OrderChip>() : new Map(prev.chips);
          for (const id of ids) next.delete(id);
          for (const [id, chip] of found) next.set(id, chip);
          return { accountId, chips: next };
        });
        chipsInFlightRef.current = null;
        setChipsSettled((n) => n + 1);
      } catch {
        // Keep the chips already shown; the next change retries. A failed chip lookup must never break the Inbox.
        if (chipsInFlightRef.current === read) chipsInFlightRef.current = null;
      }
    }, 250);
  }, [accountId, orderFiltersEnabled, conversations, orderStateVersion, chipsSettled, cancelChipsRead]);

  // Logistics / Shalom / payment changes: refresh chips, and reload the list only while a server-side filter is active.
  useEffect(() => {
    const onChange = () => {
      setOrderStateVersion((v) => v + 1);
      if (filtersActiveRef.current) setRetryToken((n) => n + 1);
    };
    window.addEventListener(LOGISTICS_CHANGED_EVENT, onChange);
    window.addEventListener(SHIPMENT_CHANGED_EVENT, onChange);
    window.addEventListener(PAYMENTS_CHANGED_EVENT, onChange);
    return () => {
      window.removeEventListener(LOGISTICS_CHANGED_EVENT, onChange);
      window.removeEventListener(SHIPMENT_CHANGED_EVENT, onChange);
      window.removeEventListener(PAYMENTS_CHANGED_EVENT, onChange);
    };
  }, []);

  // Tag definitions for the filter picker — loaded once (labels/colours
  // stay stable regardless of which conversations happen to be loaded),
  // and again whenever `tagCatalogVersion` bumps (a NEW tag definition
  // was created elsewhere — see the prop doc above). Assigning/removing
  // an existing tag never touches this dependency, so it never
  // refetches for that.
  useEffect(() => {
    if (!accountId) return;

    const supabase = createClient();
    let cancelled = false;
    (async () => {
      const { data } = await supabase
        .from("tags")
        .select("*")
        .eq("account_id", accountId)
        .order("name");
      if (!cancelled && data) setTags(data as Tag[]);
    })();
    return () => {
      cancelled = true;
    };
  }, [accountId, tagCatalogVersion]);

  // Company options are derived from the loaded conversations — there's no
  // separate companies table, and only companies with a live conversation
  // are worth offering as an inbox filter.
  const companies = useMemo(() => {
    const set = new Set<string>();
    for (const c of conversations) {
      const co = c.contact?.company?.trim();
      if (co) set.add(co);
    }
    return Array.from(set).sort((a, b) => a.localeCompare(b));
  }, [conversations]);

  const tagsById = useMemo(() => {
    const m = new Map<string, Tag>();
    for (const t of tags) m.set(t.id, t);
    return m;
  }, [tags]);

  const filtered = useMemo(() => {
    let result = conversations;

    if (filter === "unread") {
      result = result.filter((c) => c.unread_count > 0);
    } else if (filter === "needs_human") {
      result = result.filter((c) => needsHumanAttention(c));
    } else if (filter === "payment_pending") {
      const pending = new Set(canViewPaymentPending ? activePaymentIds : []);
      result = result.filter((c) => pending.has(c.id));
    } else if (filter !== "all") {
      result = result.filter((c) => c.status === filter);
    }

    // A reassignment arriving through realtime moves the chat out of (or into) the chosen assignee.
    if (unassignedOnly) {
      result = result.filter((c) => !c.assigned_agent_id && !logisticsIds.has(c.id));
    } else if (assignee !== ALL_ASSIGNEES) {
      result = result.filter((c) => c.assigned_agent_id === assignee);
    }

    // Contact-based filters (tags via OR logic, exact company match).
    if (selectedTagIds.length > 0 || selectedCompany !== null) {
      result = result.filter((c) =>
        matchesContactFilters(c, {
          tagIds: selectedTagIds,
          company: selectedCompany,
        })
      );
    }

    if (searchMode === "dni") {
      result = result.filter((c) => orderOnlyIds.has(c.id));
    } else if (appliedSearch.trim()) {
      // Same normalization as the database query, so a phone typed as
      // "+51 987-654-321" is not filtered out again here.
      const plan = planInboxSearch(appliedSearch);
      result = result.filter((c) => matchesInboxSearch(c, plan, orderOnlyIds));
    }

    // Estado / Cobranza: the SET came from the server. A chat that arrived later (realtime) is shown only when its own chip matches, and a
    // The server result is authoritative: a stale chip cannot hide a confirmed match.
    // Only conversations inserted later by realtime need a matching chip.
    if (filtersActive) {
      result = result.filter((c) => serverMatchedIds.has(c.id) || chipMatchesFilters(chips.get(c.id), stateFilter, financialFilter));
    }

    return result;
  }, [conversations, filter, appliedSearch, searchMode, selectedTagIds, selectedCompany, orderOnlyIds, filtersActive, chips, serverMatchedIds, stateFilter, financialFilter, canViewPaymentPending, activePaymentIds, assignee, unassignedOnly, logisticsIds]);

  const toggleTag = useCallback((id: string) => {
    setSelectedTagIds((prev) =>
      prev.includes(id) ? prev.filter((t) => t !== id) : [...prev, id]
    );
  }, []);

  const clearContactFilters = useCallback(() => {
    setSelectedTagIds([]);
    setSelectedCompany(null);
    setStateFilter("all");
    setFinancialFilter("all");
    setChosenAssignee(ALL_ASSIGNEES);
  }, []);

  const hasContactFilters =
    selectedTagIds.length > 0 || selectedCompany !== null || filtersActive || assignee !== ALL_ASSIGNEES;

  const handleSearchChange = useCallback(
    (e: React.ChangeEvent<HTMLInputElement>) => {
      setSearch(e.target.value);
    },
    []
  );

  const handleSelect = useCallback(
    (conv: Conversation) => {
      onSelect(conv);
    },
    [onSelect]
  );

  const activeFilter = FILTER_OPTIONS.find((o) => o.value === filter);

  const paymentListLoading = paymentFilterActive && paymentMarkersStatus === "loading";
  const paymentListError = paymentFilterActive && paymentMarkersStatus === "error";
  const showStaleResults = loadError && lastSuccessfulQuery === queryKey && filtered.length > 0 && !paymentListError && !paymentListLoading;

  return (
    // w-full on mobile so the list occupies the whole viewport when it's
    // the single pane showing; fixed 320px on desktop where it shares the
    // row with the thread + contact sidebar.
    <div className="flex h-full w-full flex-col border-r border-border bg-card lg:w-80">
      {/* Search + Filter */}
      <div className="space-y-2 border-b border-border p-3">
        <div className="flex items-center gap-2">
          <div className="relative min-w-0 flex-1">
            <Search className="absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
            <Input
              value={search}
              onChange={handleSearchChange}
              disabled={searchMode === "dni"}
              placeholder={t("searchPlaceholder")}
              aria-label="Buscar conversaciones"
              className="border-border bg-muted pl-9 text-sm text-foreground placeholder-muted-foreground focus:border-primary/50"
            />
          </div>
          {canSearchConfirmedDni && (
            <DropdownMenu>
              <DropdownMenuTrigger aria-label="Buscar por" className="inline-flex shrink-0 items-center gap-1 rounded-md border border-border px-2 py-2 text-xs">
                Buscar por <ChevronDown className="h-3 w-3" />
              </DropdownMenuTrigger>
              <DropdownMenuContent align="end">
                <DropdownMenuItem onClick={() => { setSearchMode("conversations"); setDniInput(""); setSubmittedDni(""); }}>
                  Conversaciones
                </DropdownMenuItem>
                <DropdownMenuItem onClick={() => { setSearchMode("dni"); setSearch(""); setSubmittedDni(""); }}>
                  DNI / Carné de extranjería
                </DropdownMenuItem>
              </DropdownMenuContent>
            </DropdownMenu>
          )}
        </div>
        {searchMode === "dni" && canSearchConfirmedDni && (
          <form className="flex gap-2" onSubmit={(event) => { event.preventDefault(); setSubmittedDni(normalizeOrderDocumentSearch(dniInput) ?? ""); }}>
            <Input
              inputMode="numeric"
              autoComplete="off"
              value={dniInput}
              onChange={(event) => { setDniInput(event.target.value); setSubmittedDni(""); }}
              placeholder="DNI / Carné de extranjería"
              aria-label="DNI / Carné de extranjería"
              className="min-w-0 flex-1 border-border bg-muted text-sm"
            />
            <Button type="submit" aria-label="Buscar documento" disabled={normalizeOrderDocumentSearch(dniInput) === null} size="sm">
              <Search className="h-4 w-4" />
            </Button>
          </form>
        )}
        {searchMode === "dni" && submittedDni && !loading && !loadError && (
          <p className="text-xs text-muted-foreground" role="status">
            {dniOrdersFound === 0 && !chatFound ? (chatFound === null ? "No se encontraron pedidos confirmados." : "No se encontró en pedidos confirmados ni en los chats.") :
              filtered.length === 0 ? (chatFound ? "Documento encontrado sin conversación accesible." : "Pedido encontrado sin conversación accesible.") :
              `${filtered.length} conversación(es) vinculada(s)${dniTruncated ? (chatFound ? " (hay más resultados)" : " (más pedidos disponibles)") : ""}.${chatFound ? " Incluye documentos detectados en el chat, sin verificar." : ""}`}
          </p>
        )}

        <div className="flex flex-wrap items-center gap-1">
          <DropdownMenu>
            <DropdownMenuTrigger className="inline-flex items-center justify-center h-7 gap-1 px-2 text-xs text-muted-foreground hover:text-foreground rounded-md hover:bg-muted">
                {activeFilter?.label ?? t("filterAll")}
                <ChevronDown className="h-3 w-3" />
            </DropdownMenuTrigger>
            <DropdownMenuContent
              align="start"
              className="border-border bg-popover"
            >
              {FILTER_OPTIONS.map((opt) => (
                <DropdownMenuItem
                  key={opt.value}
                  onClick={() => setFilter(opt.value)}
                  className={cn(
                    "text-sm",
                    filter === opt.value
                      ? "text-primary"
                      : "text-popover-foreground"
                  )}
                >
                  {opt.label}
                </DropdownMenuItem>
              ))}
            </DropdownMenuContent>
          </DropdownMenu>

          {tags.length > 0 && (
            <DropdownMenu>
              <DropdownMenuTrigger
                className={cn(
                  "inline-flex items-center justify-center h-7 gap-1 px-2 text-xs rounded-md hover:bg-muted",
                  selectedTagIds.length > 0
                    ? "text-primary"
                    : "text-muted-foreground hover:text-foreground"
                )}
              >
                {t("tags")}
                {selectedTagIds.length > 0 && (
                  <span className="flex h-4 min-w-4 items-center justify-center rounded-full bg-primary px-1 text-[10px] font-bold text-primary-foreground">
                    {selectedTagIds.length}
                  </span>
                )}
                <ChevronDown className="h-3 w-3" />
              </DropdownMenuTrigger>
              <DropdownMenuContent
                align="start"
                className="max-h-64 w-56 border-border bg-popover"
              >
                {tags.map((t) => (
                  <DropdownMenuCheckboxItem
                    key={t.id}
                    checked={selectedTagIds.includes(t.id)}
                    onCheckedChange={() => toggleTag(t.id)}
                    className="text-sm text-popover-foreground"
                  >
                    <span className="flex items-center gap-2">
                      <span
                        className="h-2 w-2 shrink-0 rounded-full"
                        style={{ backgroundColor: t.color }}
                      />
                      <span className="truncate">{t.name}</span>
                    </span>
                  </DropdownMenuCheckboxItem>
                ))}
              </DropdownMenuContent>
            </DropdownMenu>
          )}

          {showAssignees && roster.length > 1 && (
            <DropdownMenu>
              <DropdownMenuTrigger
                aria-label={t("bySeller")}
                className={cn(
                  "inline-flex max-w-32 items-center justify-center h-7 gap-1 px-2 text-xs rounded-md hover:bg-muted",
                  assignee !== ALL_ASSIGNEES ? "text-primary" : "text-muted-foreground hover:text-foreground"
                )}
              >
                <span className="truncate">{assigneeLabel}</span>
                <ChevronDown className="h-3 w-3 shrink-0" />
              </DropdownMenuTrigger>
              <DropdownMenuContent align="start" className="max-h-64 w-52 border-border bg-popover">
                {[
                  { value: ALL_ASSIGNEES, label: t("allSellers") },
                  { value: UNASSIGNED, label: t("unassigned") },
                  ...roster.filter((m) => m.eligible).map((m) => ({ value: m.user_id, label: m.full_name || m.user_id })),
                ].map((opt) => (
                  <DropdownMenuItem
                    key={opt.value}
                    onClick={() => setChosenAssignee(opt.value)}
                    className={cn("text-sm", assignee === opt.value ? "text-primary" : "text-popover-foreground")}
                  >
                    <span className="truncate">{opt.label}</span>
                  </DropdownMenuItem>
                ))}
              </DropdownMenuContent>
            </DropdownMenu>
          )}

          {orderFiltersEnabled && (
            <DropdownMenu>
              <DropdownMenuTrigger
                aria-label={t("orderState")}
                className={cn(
                  "inline-flex max-w-32 items-center justify-center h-7 gap-1 px-2 text-xs rounded-md hover:bg-muted",
                  stateFilter !== "all" ? "text-primary" : "text-muted-foreground hover:text-foreground"
                )}
              >
                <span className="truncate">
                  {stateFilter === "all" ? t("orderState") : t(`orderStates.${stateFilter}`)}
                </span>
                <ChevronDown className="h-3 w-3 shrink-0" />
              </DropdownMenuTrigger>
              <DropdownMenuContent align="start" className="w-52 border-border bg-popover">
                <DropdownMenuItem
                  onClick={() => setStateFilter("all")}
                  className={cn("text-sm", stateFilter === "all" ? "text-primary" : "text-popover-foreground")}
                >
                  {t("orderStateAll")}
                </DropdownMenuItem>
                {ORDER_STATES.map((value) => (
                  <DropdownMenuItem
                    key={value}
                    onClick={() => setStateFilter(value)}
                    className={cn("text-sm", stateFilter === value ? "text-primary" : "text-popover-foreground")}
                  >
                    {t(`orderStates.${value}`)}
                  </DropdownMenuItem>
                ))}
              </DropdownMenuContent>
            </DropdownMenu>
          )}

          {orderFiltersEnabled && (
            <DropdownMenu>
              <DropdownMenuTrigger
                aria-label={t("orderFinancial")}
                className={cn(
                  "inline-flex max-w-32 items-center justify-center h-7 gap-1 px-2 text-xs rounded-md hover:bg-muted",
                  financialFilter !== "all" ? "text-primary" : "text-muted-foreground hover:text-foreground"
                )}
              >
                <span className="truncate">
                  {financialFilter === "all" ? t("orderFinancial") : t(`orderFinancials.${financialFilter}`)}
                </span>
                <ChevronDown className="h-3 w-3 shrink-0" />
              </DropdownMenuTrigger>
              <DropdownMenuContent align="start" className="w-44 border-border bg-popover">
                <DropdownMenuItem
                  onClick={() => setFinancialFilter("all")}
                  className={cn("text-sm", financialFilter === "all" ? "text-primary" : "text-popover-foreground")}
                >
                  {t("orderFinancialAll")}
                </DropdownMenuItem>
                {FINANCIAL_FILTERS.map((value) => (
                  <DropdownMenuItem
                    key={value}
                    onClick={() => setFinancialFilter(value)}
                    className={cn("text-sm", financialFilter === value ? "text-primary" : "text-popover-foreground")}
                  >
                    {t(`orderFinancials.${value}`)}
                  </DropdownMenuItem>
                ))}
              </DropdownMenuContent>
            </DropdownMenu>
          )}

          {companies.length > 0 && (
            <DropdownMenu>
              <DropdownMenuTrigger
                className={cn(
                  "inline-flex max-w-40 items-center justify-center h-7 gap-1 px-2 text-xs rounded-md hover:bg-muted",
                  selectedCompany
                    ? "text-primary"
                    : "text-muted-foreground hover:text-foreground"
                )}
              >
                <span className="truncate">{selectedCompany ?? t("company")}</span>
                <ChevronDown className="h-3 w-3 shrink-0" />
              </DropdownMenuTrigger>
              <DropdownMenuContent
                align="start"
                className="max-h-64 w-56 border-border bg-popover"
              >
                <DropdownMenuItem
                  onClick={() => setSelectedCompany(null)}
                  className={cn(
                    "text-sm",
                    selectedCompany === null
                      ? "text-primary"
                      : "text-popover-foreground"
                  )}
                >
                  {t("allCompanies")}
                </DropdownMenuItem>
                {companies.map((co) => (
                  <DropdownMenuItem
                    key={co}
                    onClick={() => setSelectedCompany(co)}
                    className={cn(
                      "text-sm",
                      selectedCompany === co
                        ? "text-primary"
                        : "text-popover-foreground"
                    )}
                  >
                    <span className="truncate">{co}</span>
                  </DropdownMenuItem>
                ))}
              </DropdownMenuContent>
            </DropdownMenu>
          )}
        </div>

        {hasContactFilters && (
          <div className="flex flex-wrap items-center gap-1">
            {selectedTagIds.map((id) => {
              const tag = tagsById.get(id);
              return (
                <button
                  key={id}
                  onClick={() => toggleTag(id)}
                  className="inline-flex items-center gap-1 rounded-full bg-muted px-2 py-0.5 text-[11px] text-foreground hover:bg-muted/70"
                >
                  <span
                    className="h-1.5 w-1.5 shrink-0 rounded-full"
                    style={{ backgroundColor: tag?.color ?? "var(--muted-foreground)" }}
                  />
                  <span className="max-w-24 truncate">{tag?.name ?? t("tags")}</span>
                  <X className="h-3 w-3" />
                </button>
              );
            })}
            {orderFiltersEnabled && stateFilter !== "all" && (
              <button
                onClick={() => setStateFilter("all")}
                className="inline-flex items-center gap-1 rounded-full bg-muted px-2 py-0.5 text-[11px] text-foreground hover:bg-muted/70"
              >
                <span className="max-w-28 truncate">{t(`orderStates.${stateFilter}`)}</span>
                <X className="h-3 w-3" />
              </button>
            )}
            {orderFiltersEnabled && financialFilter !== "all" && (
              <button
                onClick={() => setFinancialFilter("all")}
                className="inline-flex items-center gap-1 rounded-full bg-muted px-2 py-0.5 text-[11px] text-foreground hover:bg-muted/70"
              >
                <span className="max-w-28 truncate">{t(`orderFinancials.${financialFilter}`)}</span>
                <X className="h-3 w-3" />
              </button>
            )}
            {assignee !== ALL_ASSIGNEES && (
              <button
                onClick={() => setChosenAssignee(ALL_ASSIGNEES)}
                className="inline-flex items-center gap-1 rounded-full bg-muted px-2 py-0.5 text-[11px] text-foreground hover:bg-muted/70"
              >
                <span className="max-w-24 truncate">{assigneeLabel}</span>
                <X className="h-3 w-3" />
              </button>
            )}
            {selectedCompany && (
              <button
                onClick={() => setSelectedCompany(null)}
                className="inline-flex items-center gap-1 rounded-full bg-muted px-2 py-0.5 text-[11px] text-foreground hover:bg-muted/70"
              >
                <span className="max-w-24 truncate">{selectedCompany}</span>
                <X className="h-3 w-3" />
              </button>
            )}
            <button
              onClick={clearContactFilters}
              className="px-1 text-[11px] text-muted-foreground hover:text-foreground"
            >
              {t("clearAll")}
            </button>
          </div>
        )}
      </div>

      {/* Conversation Items.
          `min-h-0` is load-bearing: a flex child defaults to
          min-height:auto, so without it this ScrollArea grows to fit
          every conversation instead of shrinking to the remaining
          space — the list then overflows and gets clipped by the
          parent's overflow-hidden with no scrollbar (issue #229). */}
      {showStaleResults && (
        <div role="alert" className="flex items-center gap-2 border-b border-border p-2 text-xs text-muted-foreground">
          <span className="flex-1">{t("staleResults")}</span>
          <Button type="button" variant="outline" size="sm" onClick={() => setRetryToken(n => n + 1)}>{t("retry")}</Button>
        </div>
      )}
      <ScrollArea className="min-h-0 flex-1">
        {loading || paymentListLoading ? (
          <div className="flex items-center justify-center py-12">
            <div className="h-5 w-5 animate-spin rounded-full border-2 border-primary border-t-transparent" />
          </div>
        ) : (loadError && !showStaleResults) || paymentListError ? (
          <div
            role="alert"
            className="flex flex-col items-center gap-3 px-4 py-12 text-center"
          >
            <p className="text-sm text-destructive">{t("loadError")}</p>
            <Button
              type="button"
              variant="outline"
              size="sm"
              onClick={() => {
                setLoadError(false);
                setRetryToken((n) => n + 1);
                if (paymentListError) {
                  setPaymentMarkersStatus("loading");
                  setPaymentRetryToken((n) => n + 1);
                }
              }}
            >
              {t("retry")}
            </Button>
          </div>
        ) : filtered.length === 0 ? (
          <div className="px-4 py-12 text-center">
            <p className="text-sm text-muted-foreground">{t("noConversations")}</p>
          </div>
        ) : (
          <KeepListPosition activeId={activeConversationId} ids={filtered.map((c) => c.id)}>
            {orderTruncated && appliedSearch.trim() && (
              <p
                role="status"
                className="border-b border-border bg-amber-500/10 px-3 py-2 text-xs text-amber-700 dark:text-amber-400"
              >
                {t("orderMatchesTruncated")}
              </p>
            )}
            {filtered.map((conv) => (
              <ConversationItem
                key={conv.id}
                conversation={conv}
                matchedByOrder={orderOnlyIds.has(conv.id)}
                orderChip={chips.get(conv.id)}
                assigneeName={conv.assigned_agent_id ? assigneeNames.get(conv.assigned_agent_id) : undefined}
                paymentPending={canViewPaymentPending && isPaymentPendingActive(paymentPendingByConversation.get(conv.id), paymentClock)}
                isActive={conv.id === activeConversationId}
                onSelect={handleSelect}
                t={t}
              />
            ))}
          </KeepListPosition>
        )}
      </ScrollArea>
    </div>
  );
}

interface ConversationItemProps {
  conversation: Conversation;
  /** Found only through the phone of one of its orders (FIX 02). */
  matchedByOrder?: boolean;
  /** State + Cobranza chips of the chat's confirmed order (absent for chats without one). */
  orderChip?: OrderChip;
  /** Who owns the chat; absent when unassigned or not shown to this user. */
  assigneeName?: string;
  paymentPending?: boolean;
  isActive: boolean;
  onSelect: (conversation: Conversation) => void;
  t: ReturnType<typeof useTranslations>;
}

function ConversationItem({
  conversation,
  matchedByOrder = false,
  orderChip,
  assigneeName,
  paymentPending = false,
  isActive,
  onSelect,
  t,
}: ConversationItemProps) {
  const contact = conversation.contact;
  const displayName = contactLabel(contact, t("unknown"));
  const initials = displayName.charAt(0).toUpperCase();
  const dateFnsLocale = useDateFnsLocale();

  const handleClick = useCallback(() => {
    onSelect(conversation);
  }, [onSelect, conversation]);

  const timeAgo = conversation.last_message_at
    ? formatDistanceToNow(new Date(conversation.last_message_at), {
        addSuffix: false,
        locale: dateFnsLocale,
      })
    : "";

  // Compact badges (P3) — `contact.tags` is already embedded by
  // INBOX_CONVERSATION_SELECT's join (src/lib/inbox/conversations.ts);
  // this is pure presentation over data already in memory, never a
  // new query per row. Max 2 chips shown at this card width; the rest
  // collapse into a single "+N" chip rather than wrapping the row
  // onto a third/fourth line.
  const visibleTags = contact?.tags?.slice(0, 2) ?? [];
  const hiddenTagCount = (contact?.tags?.length ?? 0) - visibleTags.length;

  return (
    <button
      data-conversation-id={conversation.id}
      onClick={handleClick}
      className={cn(
        "flex w-full items-start gap-3 px-3 py-3 text-left transition-colors hover:bg-muted/50",
        isActive && "border-l-2 border-primary bg-muted/70"
      )}
    >
      {/* Avatar */}
      <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-muted text-sm font-medium text-foreground">
        {contact?.avatar_url ? (
          <img
            src={contact.avatar_url}
            alt={displayName}
            className="h-10 w-10 rounded-full object-cover"
          />
        ) : (
          initials
        )}
      </div>

      {/* Content */}
      <div className="min-w-0 flex-1">
        <div className="flex items-center justify-between gap-2">
          <span className="truncate text-sm font-medium text-foreground">
            {displayName}
          </span>
          <span className="shrink-0 text-[10px] text-muted-foreground">{timeAgo}</span>
        </div>
        <div className="mt-0.5 flex items-center justify-between gap-2">
          <p className="truncate text-xs text-muted-foreground">
            {conversation.last_message_text || t("noMessagesYet")}
          </p>
          <div className="flex shrink-0 items-center gap-1.5">
            {needsHumanAttention(conversation) && (
              <span
                className="flex h-4 w-4 items-center justify-center rounded-full bg-amber-500/15 text-amber-600 dark:text-amber-400"
                title={t("needsHumanAttention")}
              >
                <Hand className="h-2.5 w-2.5" />
              </span>
            )}
            {conversation.unread_count > 0 && (
              <span className="flex h-4 min-w-4 items-center justify-center rounded-full bg-primary px-1 text-[10px] font-bold text-primary-foreground">
                {conversation.unread_count}
              </span>
            )}
          </div>
        </div>
        {matchedByOrder && (
          <span
            className="mt-1 inline-block rounded-full bg-sky-500/15 px-1.5 py-0.5 text-[9px] font-medium text-sky-700 dark:text-sky-400"
            title={t("matchedByOrderHint")}
          >
            {t("matchedByOrder")}
          </span>
        )}
        {(assigneeName || paymentPending || orderChip || visibleTags.length > 0) && (
          <div className="mt-1 flex flex-wrap items-center gap-1">
            {assigneeName && (
              <span className="max-w-24 truncate rounded-full bg-primary/10 px-1.5 py-0.5 text-[9px] font-medium text-primary" title={assigneeName}>
                {assigneeName.split(" ")[0]}
              </span>
            )}
            {paymentPending && (
              <span className="shrink-0 whitespace-nowrap rounded-full bg-amber-500/15 px-1.5 py-0.5 text-[9px] font-medium text-amber-600 dark:text-amber-400"
                title="Caduca 24 horas después de enviar los métodos de pago">◷ Pago pendiente</span>
            )}
            {orderChip && (
              <>
                <span
                  className={cn("shrink-0 whitespace-nowrap rounded-full px-1.5 py-0.5 text-[9px] font-medium", ORDER_STATE_TONE[orderChip.status])}
                  title={t("orderState")}
                >
                  {t(`orderStates.${orderChip.status}`)}
                </span>
                {orderChip.financial && (
                  <span
                    className={cn("shrink-0 whitespace-nowrap rounded-full px-1.5 py-0.5 text-[9px] font-medium", FINANCIAL_TONE[orderChip.financial])}
                    title={t("orderFinancial")}
                  >
                    {t(`orderFinancials.${orderChip.financial}`)}
                  </span>
                )}
              </>
            )}
            {visibleTags.map((tag) => (
              <span
                key={tag.id}
                className="max-w-16 truncate rounded-full px-1.5 py-0.5 text-[9px] font-medium"
                style={{ backgroundColor: `${tag.color}20`, color: tag.color }}
                title={tag.name}
              >
                {tag.name}
              </span>
            ))}
            {hiddenTagCount > 0 && (
              <span
                className="shrink-0 rounded-full bg-muted px-1.5 py-0.5 text-[9px] font-medium text-muted-foreground"
                title={contact?.tags?.slice(2).map((t) => t.name).join(", ")}
              >
                +{hiddenTagCount}
              </span>
            )}
          </div>
        )}
      </div>
    </button>
  );
}
