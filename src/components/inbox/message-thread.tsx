"use client";

import { ContactPhoneLine } from "@/components/contacts/contact-phone-line";
import { contactLabel } from "@/lib/contacts/display";
import { useState, useEffect, useLayoutEffect, useCallback, useRef, useMemo } from "react";
import { createClient } from "@/lib/supabase/client";
import { useAuth } from "@/hooks/use-auth";
import { useInboxAssignees } from "@/hooks/use-inbox-assignees";
import { usePresence } from "@/hooks/use-presence";
import { PresenceDot } from "@/components/presence/presence-dot";
import { presenceLabel } from "@/lib/presence";
import { cn } from "@/lib/utils";
import type {
  Conversation,
  Message,
  MessageReaction,
  Contact,
  ConversationStatus,
  MessageTemplate,
  Profile,
  InteractiveMessagePayload,
} from "@/types";
import {
  MessageSquare,
  ChevronDown,
  UserPlus,
  Check,
  Clock,
  ArrowLeft,
  RefreshCw,
  PanelRightOpen,
  PanelRightClose,
  Zap,
  Ban,
} from "lucide-react";
import { format, isToday, isYesterday, differenceInHours } from "date-fns";
import type { Locale } from "date-fns";
import { useTranslations } from "next-intl";
import { useDateFnsLocale } from "@/lib/date-locale";
import { Badge } from "@/components/ui/badge";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { MessageBubble } from "./message-bubble";
import { MessageActions } from "./message-actions";
import { MediaLightbox } from "./media-lightbox";
import { collectMediaGallery } from "@/lib/media/gallery";
import {
  MessageComposer,
  CHAT_MEDIA_BUCKET,
  type SendMediaPayload,
} from "./message-composer";
import { deleteAccountMedia } from "@/lib/storage/upload-media";
import { TemplatePicker } from "./template-picker";
import { AiThreadBanner } from "./ai-thread-banner";
import { buildReplyPreview, type ReplyQuoteData } from "./reply-quote";
import { renderTemplateBody } from "@/lib/whatsapp/template-body";
import { useContactFepWindow } from "@/hooks/use-contact-fep-window";
import { formatRemaining } from "@/lib/whatsapp/fep-window";
import { toast } from "sonner";
import { useCan } from "@/hooks/use-can";
import { FlowStartPicker } from "./flow-start-picker";
import { FollowUpStopButton } from "./follow-up-stop-button";
import { CallingPanel } from "./calling-panel";
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
  DialogDescription,
  DialogFooter,
} from "@/components/ui/dialog";
import { Button } from "@/components/ui/button";
import {
  isNearBottom,
  isOptimisticMessageReplacement,
  shouldFollowLatest,
} from "@/lib/inbox/message-scroll";
import {
  applyLatestPage,
  fetchLatestPage,
  fetchOlderPage,
  mergeMessages,
  oldestCursor,
} from "@/lib/inbox/message-window";

/** Distance from the top (px) at which the next older page is requested while scrolling up. */
const LOAD_OLDER_THRESHOLD_PX = 160;

type ReplyDraft = ReplyQuoteData;

interface MessageThreadProps {
  conversation: Conversation | null;
  contact: Contact | null;
  messages: Message[];
  onMessagesLoaded: (messages: Message[]) => void;
  onNewMessage: (message: Message) => void;
  /** Restores list activity if an optimistic outgoing message fails. */
  onMessageActivityFailed: (message: Message) => void;
  /** Releases optimistic rollback state once the send request succeeds. */
  onMessageActivityConfirmed: (tempMessageId: string) => void;
  onUpdateMessage: (id: string, updates: Partial<Message>) => void;
  onStatusChange: (conversationId: string, status: ConversationStatus) => void;
  onAssignChange: (
    conversationId: string,
    assignedAgentId: string | null,
  ) => void;
  /**
   * On mobile, the thread is shown full-screen with the conversation list
   * hidden. This callback lets the page deselect the active conversation
   * and reveal the list again. Rendered as a back-arrow in the header on
   * mobile only.
   */
  onBack?: () => void;
  /**
   * Increment to force the messages + reactions fetch effects to refire.
   * Parent bumps this on realtime reconnect / tab visibility → visible
   * so the open thread catches up on any events sent while the WS was
   * disconnected or the tab was throttled. Optional so existing callers
   * keep working.
   */
  resyncToken?: number;
  /**
   * Fired by the manual-refresh button in the thread header. The parent
   * typically bumps the same `resyncToken` it controls — this gives the
   * user a way to force a refetch when they suspect realtime missed an
   * event (or they're impatient). Optional so existing callers keep
   * working; the button is only rendered when this is provided.
   */
  onRefresh?: () => void;
  /**
   * Desktop-only contact-panel toggle. The page owns the open/closed
   * state (it's the one that renders the sidebar), so the thread just
   * reflects it and asks the page to flip it. Both optional so existing
   * callers keep working; the toggle button only renders when
   * `onToggleContactPanel` is wired up.
   */
  contactPanelOpen?: boolean;
  onToggleContactPanel?: () => void;
  /**
   * Fired right after a successful block, so the parent can drop this
   * conversation out of the normal Inbox list immediately and clear
   * the active selection if it was the one open. Optional so existing
   * callers keep working (the Block action itself only needs
   * `canSendMessages` to render, independent of this being wired up).
   */
  onContactBlocked?: (conversationId: string) => void;
}

function formatDateSeparator(
  dateStr: string,
  t: ReturnType<typeof useTranslations>,
  dateFnsLocale: Locale,
): string {
  const date = new Date(dateStr);
  if (isToday(date)) return t("today");
  if (isYesterday(date)) return t("yesterday");
  return format(date, "MMMM d, yyyy", { locale: dateFnsLocale });
}

function groupMessagesByDate(messages: Message[]) {
  const groups: { date: string; messages: Message[] }[] = [];
  let currentDate = "";

  for (const msg of messages) {
    const day = format(new Date(msg.created_at), "yyyy-MM-dd");
    if (day !== currentDate) {
      currentDate = day;
      groups.push({ date: msg.created_at, messages: [msg] });
    } else {
      groups[groups.length - 1].messages.push(msg);
    }
  }

  return groups;
}

const STATUS_OPTIONS: { label: string; value: ConversationStatus; color: string }[] = [
  { label: "Open", value: "open", color: "text-primary" },
  { label: "Pending", value: "pending", color: "text-amber-400" },
  { label: "Closed", value: "closed", color: "text-muted-foreground" },
];

/**
 * WhatsApp-style doodle background applied to the chat area (both the
 * active thread and the empty state). The SVG tile lives at
 * `/public/inbox-doodle.svg`; the slate-950 colour sits underneath so
 * the doodles read as a subtle pattern rather than a stark grid.
 *
 * Defined once at module scope so the two render paths can't drift —
 * if we ever switch the asset, both spots update together.
 */
const DOODLE_BG_CLASSES =
  "bg-background bg-[url('/inbox-doodle.svg')] bg-repeat";

export function MessageThread({
  conversation,
  contact,
  messages,
  onMessagesLoaded,
  onNewMessage,
  onMessageActivityFailed,
  onMessageActivityConfirmed,
  onUpdateMessage,
  onStatusChange,
  onAssignChange,
  onBack,
  resyncToken = 0,
  onRefresh,
  contactPanelOpen,
  onToggleContactPanel,
  onContactBlocked,
}: MessageThreadProps) {
  const t = useTranslations("Inbox.messageThread");
  const tTimer = useTranslations("Inbox.sessionTimer");
  const tQuote = useTranslations("Inbox.replyQuote");
  const dateFnsLocale = useDateFnsLocale();

  const { user, profile: ownProfile } = useAuth();
  // Logistics neither sees nor changes who owns a chat.
  const showAssignment = ownProfile?.operational_role !== "logistics";
  const roster = useInboxAssignees(showAssignment ? ownProfile?.account_id ?? null : null);
  const canStartFlow = useCan("send-messages");
  // Same underlying capability as Start Flow — blocking is a write
  // operation gated the same way sending a message is (viewers can't).
  const canBlockContact = useCan("send-messages");
  const { getPresence, getRow, now } = usePresence();
  const [loading, setLoading] = useState(false);
  // Windowed history: the thread holds the latest page plus any older pages the reader asked for.
  const [hasMoreOlder, setHasMoreOlder] = useState(false);
  const [loadingOlder, setLoadingOlder] = useState(false);
  const hasMoreOlderRef = useRef(false);
  const loadingOlderRef = useRef(false);
  const messagesRef = useRef<Message[]>(messages);
  const activeConversationIdRef = useRef<string | undefined>(undefined);
  // Scroll geometry captured right before older rows are prepended, so the reader's position can be restored after layout.
  const prependAnchorRef = useRef<{ scrollHeight: number; scrollTop: number } | null>(null);
  // Discard a delayed older-page response if a resync has rebuilt the current window.
  const latestPageGenerationRef = useRef(0);
  const scrollRef = useRef<HTMLDivElement>(null);
  const scrollContentRef = useRef<HTMLDivElement>(null);
  // This is intentionally a ref: recording every pixel of a user's scroll in
  // state would rerender the entire message thread. It records the position
  // before React adds content, which lets the layout effect decide whether
  // following the latest message is allowed.
  const isNearBottomRef = useRef(true);
  const forceScrollAfterOwnSendRef = useRef(false);
  const previousMessagesRef = useRef<Message[]>([]);
  const trackedConversationIdRef = useRef<string | undefined>(undefined);
  const initialScrollPendingRef = useRef(false);
  const fetchedConversationIdRef = useRef<string | undefined>(undefined);
  const [templateModalOpen, setTemplateModalOpen] = useState(false);
  const [flowPickerOpen, setFlowPickerOpen] = useState(false);
  const [blockDialogOpen, setBlockDialogOpen] = useState(false);
  const [blocking, setBlocking] = useState(false);
  const [profiles, setProfiles] = useState<Profile[]>([]);
  const profilesByUserId = useMemo(
    () => new Map(profiles.map((profile) => [profile.user_id, profile])),
    [profiles],
  );
  const [reactions, setReactions] = useState<MessageReaction[]>([]);
  // Purely visual spin state for the manual-refresh button. The actual
  // refetch is fire-and-forget through `onRefresh` (which bumps the
  // parent's resyncToken); the 700ms spin is just feedback so the click
  // doesn't feel like a no-op. Cleared via the timer ref on unmount.
  const [isRefreshing, setIsRefreshing] = useState(false);
  const refreshTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  useEffect(() => {
    return () => {
      if (refreshTimerRef.current !== null) {
        clearTimeout(refreshTimerRef.current);
      }
    };
  }, []);
  const handleRefreshClick = useCallback(() => {
    if (isRefreshing || !onRefresh) return;
    setIsRefreshing(true);
    onRefresh();
    refreshTimerRef.current = setTimeout(() => {
      setIsRefreshing(false);
      refreshTimerRef.current = null;
    }, 700);
  }, [isRefreshing, onRefresh]);
  const [replyTo, setReplyTo] = useState<ReplyDraft | null>(null);
  // Which attachment the media viewer is showing. Lives here rather than in
  // the bubble so the viewer can page through every image/video in the
  // thread (issue #373). Paired with the conversation it belongs to and read
  // back through that check below, so switching threads closes the viewer
  // without an effect racing the messages refetch.
  const [openMedia, setOpenMedia] = useState<{
    conversationId: string;
    messageId: string;
  } | null>(null);

  // Profiles are bounded by RLS to rows the current user is allowed to
  // see — today that's just the current user, but the dropdown keeps the
  // shape ready for shared-team workspaces without a refactor.
  useEffect(() => {
    let cancelled = false;
    const supabase = createClient();
    supabase
      .from("profiles")
      .select("*")
      .order("full_name")
      .then(({ data, error }) => {
        if (cancelled) return;
        if (error) {
          console.error("Failed to fetch profiles:", error);
          return;
        }
        setProfiles((data as Profile[]) ?? []);
      });
    return () => {
      cancelled = true;
    };
  }, []);

  // 24-hour session timer
  const { fepWindow } = useContactFepWindow(contact?.id);
  const sessionInfo = useMemo(() => {
    if (!messages.length) return { expired: false, remaining: "" };

    // Find last customer message
    const lastCustomerMsg = [...messages]
      .reverse()
      .find((m) => m.sender_type === "customer");

    if (!lastCustomerMsg) return { expired: true, remaining: "No customer messages" };

    const hoursSince = differenceInHours(new Date(), new Date(lastCustomerMsg.created_at));
    const expired = hoursSince >= 24;

    if (expired) {
      return { expired: true, remaining: tTimer("expired") };
    }

    const hoursLeft = 24 - hoursSince;
    const remaining =
      hoursLeft >= 1
        ? tTimer("xhRemaining", { hours: Math.floor(hoursLeft) })
        : tTimer("xmRemaining", { minutes: Math.floor(hoursLeft * 60) });

    return { expired, remaining };
  }, [messages, tTimer]);

  // Store latest callback in a ref so fetchMessages doesn't need to
  // depend on `onMessagesLoaded` — otherwise parent re-renders can
  // cause unnecessary refetches.
  // The ref is written inside an effect so the mutation doesn't happen
  // during render (React 19 refs rule); consumers only read `.current`
  // inside the async fetch completion, which runs after the render.
  const onMessagesLoadedRef = useRef(onMessagesLoaded);
  useEffect(() => {
    onMessagesLoadedRef.current = onMessagesLoaded;
  });

  const conversationId = conversation?.id;
  // Written in an effect (React 19 refs rule); read only inside async completions and callbacks.
  useEffect(() => {
    messagesRef.current = messages;
    activeConversationIdRef.current = conversationId;
  });

  const mediaMessageId =
    openMedia && openMedia.conversationId === conversationId
      ? openMedia.messageId
      : null;
  const handleMediaChange = useCallback(
    (messageId: string | null) => {
      setOpenMedia(
        messageId && conversationId ? { conversationId, messageId } : null,
      );
    },
    [conversationId],
  );

  // Fetch messages whenever the selected conversation changes. Incoming
  // messages arriving while the thread is open are handled by realtime and
  // must remain unread until a human advisor actually replies.
  useEffect(() => {
    if (!conversationId) return;

    const supabase = createClient();
    let cancelled = false;

    (async () => {
      setLoading(true);

      // Newest page first: the PostgREST row cap can then only ever cut OLD history, never the latest messages.
      const page = await fetchLatestPage(supabase, conversationId);

      if (cancelled) return;

      if (page.error) {
        console.error("Failed to fetch messages:", page.error);
      } else {
        // A fetch for a conversation that was already loaded is a resync (reconnect, tab focus, manual refresh): keep the older
        // pages the reader loaded and any realtime rows instead of replacing the whole thread with the latest page.
        const isResync = fetchedConversationIdRef.current === conversationId;
        // This data boundary prevents a transient render of the previous
        // thread from being treated as the newly selected thread's history.
        fetchedConversationIdRef.current = conversationId;
        let nextMessages = page.messages;
        let nextHasMoreOlder = page.hasMoreOlder;
        if (isResync) {
          const applied = applyLatestPage({
            existing: messagesRef.current,
            latest: page.messages,
            latestHasMoreOlder: page.hasMoreOlder,
            existingHasMoreOlder: hasMoreOlderRef.current,
          });
          nextMessages = applied.messages;
          nextHasMoreOlder = applied.hasMoreOlder;
        }
        latestPageGenerationRef.current += 1;
        hasMoreOlderRef.current = nextHasMoreOlder;
        setHasMoreOlder(nextHasMoreOlder);
        onMessagesLoadedRef.current(nextMessages);
      }

      if (!cancelled) setLoading(false);
    })();

    return () => {
      cancelled = true;
    };
    // `resyncToken` is included so the parent can force a refetch when
    // the realtime channel reconnects or the tab regains focus —
    // realtime is best-effort and any message events sent while the WS
    // was disconnected or throttled are otherwise lost.
  }, [conversationId, resyncToken]);

  // Reactions fetch — pulls the current state from the DB. Kept separate
  // from the channel subscription below so a `resyncToken` bump just
  // refetches the rows without also tearing down and rebuilding the
  // realtime channel.
  useEffect(() => {
    if (!conversationId) {
      setReactions([]);
      return;
    }
    const supabase = createClient();
    let cancelled = false;

    (async () => {
      const { data, error } = await supabase
        .from("message_reactions")
        .select("*")
        .eq("conversation_id", conversationId);
      if (cancelled) return;
      if (error) {
        console.error("Failed to fetch reactions:", error);
        return;
      }
      setReactions((data as MessageReaction[]) ?? []);
    })();

    return () => {
      cancelled = true;
    };
  }, [conversationId, resyncToken]);

  // Reactions realtime subscription per conversation. Subscribing here
  // (not at the page level) keeps the channel scoped to the visible
  // conversation and avoids cross-conversation chatter on a busy inbox.
  useEffect(() => {
    if (!conversationId) return;
    const supabase = createClient();

    const channel = supabase
      .channel(`reactions:${conversationId}`)
      .on(
        "postgres_changes",
        {
          event: "INSERT",
          schema: "public",
          table: "message_reactions",
          filter: `conversation_id=eq.${conversationId}`,
        },
        (payload) => {
          const row = payload.new as MessageReaction;
          setReactions((prev) => {
            if (prev.some((r) => r.id === row.id)) return prev;
            // Swap any matching optimistic temp row for the real one so
            // the pill doesn't double up after a successful POST.
            const tempIdx = prev.findIndex(
              (r) =>
                r.id.startsWith("temp-") &&
                r.message_id === row.message_id &&
                r.actor_type === row.actor_type &&
                r.actor_id === row.actor_id,
            );
            if (tempIdx >= 0) {
              const copy = prev.slice();
              copy[tempIdx] = row;
              return copy;
            }
            return [...prev, row];
          });
        },
      )
      .on(
        "postgres_changes",
        {
          event: "UPDATE",
          schema: "public",
          table: "message_reactions",
          filter: `conversation_id=eq.${conversationId}`,
        },
        (payload) => {
          const row = payload.new as MessageReaction;
          setReactions((prev) => prev.map((r) => (r.id === row.id ? row : r)));
        },
      )
      .on(
        "postgres_changes",
        {
          event: "DELETE",
          schema: "public",
          table: "message_reactions",
          filter: `conversation_id=eq.${conversationId}`,
        },
        (payload) => {
          const old = payload.old as Partial<MessageReaction>;
          if (!old?.id) return;
          setReactions((prev) => prev.filter((r) => r.id !== old.id));
        },
      )
      .subscribe();

    return () => {
      supabase.removeChannel(channel);
    };
  }, [conversationId]);

  // Clear any in-progress reply draft when the active conversation changes —
  // a quote pulled from conversation A shouldn't bleed into conversation B.
  useEffect(() => {
    setReplyTo(null);
  }, [conversationId]);

  const scrollToBottom = useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;

    el.scrollTop = Math.max(0, el.scrollHeight - el.clientHeight);
    isNearBottomRef.current = true;
  }, []);

  // Load the page of messages immediately older than the oldest one held, keeping the reader exactly where they were.
  const loadOlder = useCallback(async () => {
    if (!conversationId || loadingOlderRef.current || !hasMoreOlderRef.current || fetchedConversationIdRef.current !== conversationId) return;
    const generation = latestPageGenerationRef.current;
    const cursor = oldestCursor(messagesRef.current);
    if (!cursor) return;
    loadingOlderRef.current = true;
    setLoadingOlder(true);
    const page = await fetchOlderPage(createClient(), conversationId, cursor);
    loadingOlderRef.current = false;
    setLoadingOlder(false);
    // Discard after a conversation switch or a newer resync. Otherwise stale history
    // could be inserted across a gap that the latest-page fetch intentionally reset.
    if (activeConversationIdRef.current !== conversationId || latestPageGenerationRef.current !== generation) return;
    if (page.error) {
      console.error("Failed to fetch earlier messages:", page.error);
      return;
    }
    hasMoreOlderRef.current = page.hasMoreOlder;
    setHasMoreOlder(page.hasMoreOlder);
    const merged = mergeMessages(messagesRef.current, page.messages);
    if (merged.length === messagesRef.current.length) return;
    const el = scrollRef.current;
    if (el) prependAnchorRef.current = { scrollHeight: el.scrollHeight, scrollTop: el.scrollTop };
    onMessagesLoadedRef.current(merged);
  }, [conversationId]);

  const handleThreadScroll = useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;
    isNearBottomRef.current = isNearBottom(el);
    if (el.scrollTop <= LOAD_OLDER_THRESHOLD_PX) void loadOlder();
  }, [loadOlder]);

  const addOwnOptimisticMessage = useCallback(
    (message: Message) => {
      // Agent sends always reveal their own newly-created bubble, even if the
      // agent was reading older history immediately before sending.
      forceScrollAfterOwnSendRef.current = true;
      onNewMessage(message);
    },
    [onNewMessage],
  );

  // Only follow content that was added while the reader was already at the
  // bottom (or an explicit local send). Status/reaction updates keep the same
  // ids, so they preserve the reader's exact position.
  useLayoutEffect(() => {
    if (trackedConversationIdRef.current !== conversationId) {
      trackedConversationIdRef.current = conversationId;
      initialScrollPendingRef.current = Boolean(conversationId);
      previousMessagesRef.current = [];
      isNearBottomRef.current = true;
      forceScrollAfterOwnSendRef.current = false;
    }

    if (!conversationId) return;

    if (initialScrollPendingRef.current) {
      if (fetchedConversationIdRef.current === conversationId && !loading) {
        scrollToBottom();
        initialScrollPendingRef.current = false;
        previousMessagesRef.current = messages;
      }
      return;
    }

    // Older rows were just prepended: restore the reader's exact position (absolute, so a browser's own scroll anchoring cannot
    // double-adjust) and never treat the prepended rows as "new messages to follow".
    const prependAnchor = prependAnchorRef.current;
    if (prependAnchor) {
      prependAnchorRef.current = null;
      const el = scrollRef.current;
      if (el) {
        el.scrollTop = prependAnchor.scrollTop + (el.scrollHeight - prependAnchor.scrollHeight);
        isNearBottomRef.current = isNearBottom(el);
      }
      previousMessagesRef.current = messages;
      return;
    }

    const previousMessages = previousMessagesRef.current;
    const previousMessageIds = new Set(previousMessages.map((message) => message.id));
    const hasNewMessage = messages.some(
      (message) =>
        !previousMessageIds.has(message.id) &&
        !isOptimisticMessageReplacement(previousMessages, message),
    );
    const shouldFollow = shouldFollowLatest({
      hasNewMessage,
      wasNearBottom: isNearBottomRef.current,
      isOwnOptimisticSend: forceScrollAfterOwnSendRef.current,
    });

    if (shouldFollow) scrollToBottom();

    forceScrollAfterOwnSendRef.current = false;
    previousMessagesRef.current = messages;
  }, [conversationId, loading, messages, scrollToBottom]);

  // Images and videos can alter a bubble's height after the row first mounts.
  // Keep a reader at bottom attached to the newest message, while preserving
  // history for a reader who has scrolled up. Browser scroll anchoring remains
  // enabled; this only handles the intentional follow case.
  useEffect(() => {
    const content = scrollContentRef.current;
    if (!content || typeof ResizeObserver === "undefined") return;

    const observer = new ResizeObserver(() => {
      if (!initialScrollPendingRef.current && isNearBottomRef.current) {
        scrollToBottom();
      }
    });
    observer.observe(content);
    return () => observer.disconnect();
  }, [conversationId, scrollToBottom]);

  const handleSend = useCallback(
    async (text: string, replyToId?: string, quickReplyId?: string) => {
      if (!conversation) return;

      const tempId = `temp-${Date.now()}`;

      // Optimistic update — shows the message immediately with "sending" status
      const optimisticMsg: Message = {
        id: tempId,
        conversation_id: conversation.id,
        sender_type: "agent",
        content_type: "text",
        content_text: text,
        status: "sending",
        created_at: new Date().toISOString(),
        reply_to_message_id: replyToId,
      };
      addOwnOptimisticMessage(optimisticMsg);
      setReplyTo(null);

      try {
        const res = await fetch("/api/whatsapp/send", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            conversation_id: conversation.id,
            message_type: "text",
            content_text: text,
            reply_to_message_id: replyToId,
            ...(quickReplyId ? { quick_reply_id: quickReplyId } : {}),
          }),
        });

        const payload = await res.json().catch(() => ({}));

        if (!res.ok) {
          const reason = payload?.error || `HTTP ${res.status}`;
          console.error("Failed to send message:", reason);
          toast.error(t("sendFailed", { reason }));
          // Mark the optimistic bubble as failed so the user sees what happened
          onUpdateMessage(tempId, { status: "failed" });
          onMessageActivityFailed(optimisticMsg);
          return;
        }

        // Success — the realtime INSERT event will replace the temp bubble
        // with the real DB row. If realtime hasn't arrived yet, at least
        // flip status to 'sent' so the UI stops showing "sending".
        onMessageActivityConfirmed(tempId);
        onUpdateMessage(tempId, { status: "sent" });
      } catch (err) {
        console.error("Failed to send message:", err);
        const reason = err instanceof Error ? err.message : "network error";
        toast.error(t("sendFailed", { reason }));
        onUpdateMessage(tempId, { status: "failed" });
        onMessageActivityFailed(optimisticMsg);
      }
    },
    [conversation, addOwnOptimisticMessage, onMessageActivityConfirmed, onMessageActivityFailed, onUpdateMessage]
  );

  const handleSendMedia = useCallback(
    async (payload: SendMediaPayload) => {
      if (!conversation) return;

      // Documents show their filename in our own bubble (and to the
      // recipient as the Meta caption when no caption was typed); other
      // kinds use the caption as-is. Audio carries no caption.
      const contentText =
        payload.kind === "document"
          ? payload.caption || payload.filename || "Document"
          : payload.caption;

      const tempId = `temp-${Date.now()}`;
      const optimisticMsg: Message = {
        id: tempId,
        conversation_id: conversation.id,
        sender_type: "agent",
        content_type: payload.kind,
        content_text: contentText,
        media_url: payload.mediaUrl,
        status: "sending",
        created_at: new Date().toISOString(),
        reply_to_message_id: payload.replyToId,
      };
      addOwnOptimisticMessage(optimisticMsg);
      setReplyTo(null);

      try {
        const res = await fetch("/api/whatsapp/send", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            conversation_id: conversation.id,
            message_type: payload.kind,
            media_url: payload.mediaUrl,
            content_text: contentText,
            filename: payload.filename,
            reply_to_message_id: payload.replyToId,
            voice_note: payload.voiceNote === true,
          }),
        });

        const data = await res.json().catch(() => ({}));

        if (!res.ok) {
          const reason = data?.error || `HTTP ${res.status}`;
          console.error("Failed to send media:", reason);
          toast.error(t("sendFailed", { reason }));
          onUpdateMessage(tempId, { status: "failed" });
          onMessageActivityFailed(optimisticMsg);
          // The upload never reached the recipient — GC the orphaned
          // object rather than leaving it in the public bucket forever.
          void deleteAccountMedia(CHAT_MEDIA_BUCKET, payload.path).catch(() => {});
          return;
        }

        onMessageActivityConfirmed(tempId);
        onUpdateMessage(tempId, { status: "sent" });
      } catch (err) {
        console.error("Failed to send media:", err);
        const reason = err instanceof Error ? err.message : "network error";
        toast.error(t("sendFailed", { reason }));
        onUpdateMessage(tempId, { status: "failed" });
        onMessageActivityFailed(optimisticMsg);
        void deleteAccountMedia(CHAT_MEDIA_BUCKET, payload.path).catch(() => {});
      }
    },
    [conversation, addOwnOptimisticMessage, onMessageActivityConfirmed, onMessageActivityFailed, onUpdateMessage],
  );

  const handleSendInteractive = useCallback(
    async (payload: InteractiveMessagePayload, replyToId?: string) => {
      if (!conversation) return;

      const tempId = `temp-${Date.now()}`;
      // Optimistic bubble — renders the buttons/list immediately via the
      // interactive_payload, same as the persisted row will.
      const optimisticMsg: Message = {
        id: tempId,
        conversation_id: conversation.id,
        sender_type: "agent",
        content_type: "interactive",
        content_text: payload.body,
        interactive_payload: payload,
        status: "sending",
        created_at: new Date().toISOString(),
        reply_to_message_id: replyToId,
      };
      addOwnOptimisticMessage(optimisticMsg);

      try {
        const res = await fetch("/api/whatsapp/send", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            conversation_id: conversation.id,
            message_type: "interactive",
            interactive_payload: payload,
            reply_to_message_id: replyToId,
          }),
        });

        const data = await res.json().catch(() => ({}));

        if (!res.ok) {
          const reason = data?.error || `HTTP ${res.status}`;
          console.error("Failed to send interactive message:", reason);
          toast.error(t("sendFailed", { reason }));
          onUpdateMessage(tempId, { status: "failed" });
          onMessageActivityFailed(optimisticMsg);
          return;
        }

        onMessageActivityConfirmed(tempId);
        onUpdateMessage(tempId, { status: "sent" });
      } catch (err) {
        console.error("Failed to send interactive message:", err);
        const reason = err instanceof Error ? err.message : "network error";
        toast.error(t("sendFailed", { reason }));
        onUpdateMessage(tempId, { status: "failed" });
        onMessageActivityFailed(optimisticMsg);
      }
    },
    [conversation, addOwnOptimisticMessage, onMessageActivityConfirmed, onMessageActivityFailed, onUpdateMessage],
  );

  const handleStatusChange = useCallback(
    async (status: ConversationStatus) => {
      if (!conversation) return;

      const supabase = createClient();
      await supabase
        .from("conversations")
        .update({ status })
        .eq("id", conversation.id);

      onStatusChange(conversation.id, status);
    },
    [conversation, onStatusChange]
  );

  /**
   * P0 — internal WACRM contact block. Real enforcement is entirely
   * server-side (POST /api/contacts/[id]/block, and every send/Flow/
   * Automation/AI path independently refuses a blocked contact) — this
   * handler is just the Inbox affordance: confirm, call the route,
   * surface the result, and let the parent drop the conversation out
   * of the normal list.
   */
  const handleBlockContact = useCallback(async () => {
    if (!conversation || !contact || blocking) return;
    setBlocking(true);
    try {
      const res = await fetch(`/api/contacts/${contact.id}/block`, {
        method: "POST",
      });
      if (!res.ok) {
        toast.error(t("blockContactError"));
        return;
      }
      toast.success(t("blockContactSuccess"));
      setBlockDialogOpen(false);
      onContactBlocked?.(conversation.id);
    } catch {
      toast.error(t("blockContactError"));
    } finally {
      setBlocking(false);
    }
  }, [conversation, contact, blocking, onContactBlocked, t]);

  const templateSendsInFlight = useRef<Set<string>>(new Set());

  const handleOpenTemplates = useCallback(() => {
    setTemplateModalOpen(true);
  }, []);

  const handleSendTemplate = useCallback(
    async (
      template: MessageTemplate,
      values: {
        body: string[];
        headerText?: string;
        buttonParams?: Record<number, string>;
        headerMediaUrl?: string;
        headerMediaPath?: string;
      },
    ) => {
      if (!conversation) return;

      // Single-flight per conversation+template: a double click or a quick
      // re-open of the popup can never emit the same send twice.
      const flightKey = `${conversation.id}:${template.name}:${template.language}`;
      if (templateSendsInFlight.current.has(flightKey)) return;
      templateSendsInFlight.current.add(flightKey);

      const renderedBody = renderTemplateBody(template.body_text, values.body);
      const tempId = `temp-${Date.now()}`;

      const optimisticMsg: Message = {
        id: tempId,
        conversation_id: conversation.id,
        sender_type: "agent",
        content_type: "template",
        content_text: renderedBody,
        media_url: template.header_type === "image" ? values.headerMediaUrl : undefined,
        template_name: template.name,
        status: "sending",
        created_at: new Date().toISOString(),
      };
      addOwnOptimisticMessage(optimisticMsg);

      try {
        const res = await fetch("/api/whatsapp/send", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            conversation_id: conversation.id,
            message_type: "template",
            template_name: template.name,
            template_language: template.language,
            // Structured params drive the new send-builder path
            // (header media + URL button substitution). Body values
            // are mirrored under both shapes so the route can fall
            // back if the template row isn't found locally.
            template_message_params: {
              body: values.body,
              headerText: values.headerText,
              buttonParams: values.buttonParams,
              headerMediaUrl: values.headerMediaUrl,
            },
            template_params: values.body,
            content_text: renderedBody,
          }),
        });

        const payload = await res.json().catch(() => ({}));

        if (!res.ok) {
          const reason = payload?.error || `HTTP ${res.status}`;
          console.error("Failed to send template:", reason);
          toast.error(t("sendTemplateFailed", { reason }));
          onUpdateMessage(tempId, { status: "failed" });
          onMessageActivityFailed(optimisticMsg);
          // A 4xx was refused before Meta: the staged photo was never used.
          // A 5xx may have reached Meta (uncertain) — keep the object, never retry.
          if (values.headerMediaPath && res.status >= 400 && res.status < 500) {
            onUpdateMessage(tempId, { media_url: undefined });
            void deleteAccountMedia(CHAT_MEDIA_BUCKET, values.headerMediaPath).catch(() => {});
          }
          return;
        }

        onMessageActivityConfirmed(tempId);
        onUpdateMessage(tempId, { status: "sent" });
      } catch (err) {
        // Network-level failure: the request may or may not have reached
        // Meta. No automatic retry; the agent must check the thread first.
        console.error("Failed to send template:", err);
        const reason = err instanceof Error ? err.message : "network error";
        toast.error(t("sendTemplateFailed", { reason }));
        onUpdateMessage(tempId, { status: "failed" });
        onMessageActivityFailed(optimisticMsg);
      } finally {
        templateSendsInFlight.current.delete(flightKey);
      }
    },
    [conversation, addOwnOptimisticMessage, onMessageActivityConfirmed, onMessageActivityFailed, onUpdateMessage],
  );

  // Build a quick id → Message map so reply quotes can be rendered without
  // an extra fetch — the thread already holds the full conversation.
  const messagesById = useMemo(() => {
    const map = new Map<string, Message>();
    for (const m of messages) map.set(m.id, m);
    return map;
  }, [messages]);

  // Images + videos in the thread, in order — the set the media viewer
  // pages through with ← / →.
  const mediaGallery = useMemo(() => collectMediaGallery(messages), [messages]);
  const mediaGalleryMessageIds = useMemo(
    () => new Set(mediaGallery.map((item) => item.messageId)),
    [mediaGallery],
  );

  // Bucket reactions by their target message_id for O(1) per-bubble lookup.
  const reactionsByMessageId = useMemo(() => {
    const map = new Map<string, MessageReaction[]>();
    for (const r of reactions) {
      const bucket = map.get(r.message_id);
      if (bucket) bucket.push(r);
      else map.set(r.message_id, [r]);
    }
    return map;
  }, [reactions]);

  const contactDisplayName = contactLabel(contact, "Customer");

  // Author label for a quoted message: "You" when we sent the parent,
  // contact name when the customer sent it.
  const authorLabelFor = useCallback(
    (m: Message): string => {
      const isAgentMsg =
        m.sender_type === "agent" || m.sender_type === "bot";
      return isAgentMsg ? "You" : contactDisplayName;
    },
    [contactDisplayName],
  );

  const handleStartReply = useCallback(
    (msg: Message) => {
      setReplyTo({
        id: msg.id,
        authorLabel: authorLabelFor(msg),
        preview: buildReplyPreview(msg, tQuote),
        contentType: msg.content_type,
        mediaUrl: msg.media_url,
      });
    },
    [authorLabelFor],
  );

  // Single reaction-set primitive. emoji === "" removes; otherwise adds/swaps.
  // The "toggle" semantic (pill click) is computed at the call site where the
  // current reactions for the bubble are already in scope — keeps this
  // function dependency-free w.r.t. the reaction list.
  const postReaction = useCallback(
    async (messageId: string, emoji: string) => {
      if (!user?.id || !conversation) {
        console.warn("[reactions] missing user or conversation");
        return;
      }
      if (messageId.startsWith("temp-")) {
        toast.error(t("waitForMessage"));
        return;
      }

      const convId = conversation.id;
      const userId = user.id;
      let snapshot: MessageReaction[] = [];

      // Functional updater — captures the freshest reactions list, never a
      // stale closure. Snapshot stored for rollback on POST failure.
      setReactions((prev) => {
        snapshot = prev;
        const own = prev.find(
          (r) =>
            r.message_id === messageId &&
            r.actor_type === "agent" &&
            r.actor_id === userId,
        );
        if (emoji === "") return own ? prev.filter((r) => r !== own) : prev;
        if (own) return prev.map((r) => (r === own ? { ...own, emoji } : r));
        return [
          ...prev,
          {
            id: `temp-${Date.now()}`,
            message_id: messageId,
            conversation_id: convId,
            actor_type: "agent",
            actor_id: userId,
            emoji,
            created_at: new Date().toISOString(),
          },
        ];
      });

      try {
        const res = await fetch("/api/whatsapp/react", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ message_id: messageId, emoji }),
        });
        if (!res.ok) {
          const payload = await res.json().catch(() => ({}));
          throw new Error(payload?.error || `HTTP ${res.status}`);
        }
      } catch (err) {
        const reason = err instanceof Error ? err.message : "network error";
        toast.error(t("reactionFailed", { reason }));
        setReactions(snapshot);
      }
    },
    [conversation, user?.id],
  );

  const handleAssignChange = useCallback(
    async (agentId: string | null) => {
      if (!conversation) return;

      const supabase = createClient();
      const { error } = await supabase
        .from("conversations")
        .update({ assigned_agent_id: agentId })
        .eq("id", conversation.id);

      if (error) {
        console.error("Failed to update assignment:", error);
        toast.error(t("assignmentUpdateFailed"));
        return;
      }

      onAssignChange(conversation.id, agentId);
    },
    [conversation, onAssignChange],
  );

  // Empty state — same WhatsApp-style doodle background as the active
  // thread below, so swapping between empty/selected doesn't change the
  // pattern under the user's eye.
  if (!conversation || !contact) {
    return (
      <div className={cn("flex flex-1 flex-col items-center justify-center", DOODLE_BG_CLASSES)}>
        <div className="flex h-16 w-16 items-center justify-center rounded-full bg-muted">
          <MessageSquare className="h-8 w-8 text-muted-foreground" />
        </div>
        <h3 className="mt-4 text-sm font-medium text-muted-foreground">
          {t("selectConversation")}
        </h3>
        <p className="mt-1 text-xs text-muted-foreground">
          {t("selectConversationHint")}
        </p>
      </div>
    );
  }

  const displayName = contactLabel(contact);
  const messageGroups = groupMessagesByDate(messages);
  const currentStatus = STATUS_OPTIONS.find(
    (s) => s.value === conversation.status
  );
  const assignedAgentId = conversation.assigned_agent_id ?? null;
  const currentAssignee = profiles.find((p) => p.user_id === assignedAgentId);
  const eligibleIds = new Set(roster.filter((m) => m.eligible).map((m) => m.user_id));
  const assignable = roster.length > 0 ? profiles.filter((p) => eligibleIds.has(p.user_id)) : profiles;
  const assignLabel = assignedAgentId
    ? (currentAssignee?.full_name ?? t("assigned"))
    : t("assign");

  return (
    // `min-w-0` is load-bearing: the page already puts min-w-0 on the
    // thread's flex *wrapper* (issue #165), but this root keeps the
    // default `min-width: auto`, so a single wide message (long unbroken
    // URL/word) expands the whole thread past its flex share and the chat
    // paints on top of the contact sidebar at lg+ — outgoing bubbles get
    // clipped and the hover toolbar overlaps the Tags panel. Letting the
    // root shrink lets the bubbles' break-words / max-w caps apply.
    // Issue #257.
    <div className={cn("flex min-w-0 flex-1 flex-col", DOODLE_BG_CLASSES)}>
      {/* Header — solid card surface sits on top of the doodle so the
          name/avatar/dropdowns stay legible. */}
      {/* While the incoming call box shows (role="alert"), the actions take their own row and the name gets the full width. */}
      <div className="flex items-center justify-between gap-2 border-b border-border bg-card px-3 py-3 sm:px-4 has-[[role=alert]]:flex-wrap has-[[role=alert]]:[&>div:first-child]:max-w-full has-[[role=alert]]:[&>div:last-child]:basis-full">
        {/* Keeps its own width (up to 55%): the actions on the right wrap instead of squeezing the customer's name, e.g. while a call rings. */}
        <div className="flex max-w-[55%] min-w-0 shrink-0 items-center gap-2 sm:gap-3">
          {/* Back-to-list button — mobile only. Hidden on lg+ where the
              conversation list is always visible next to the thread. */}
          {onBack && (
            <button
              type="button"
              onClick={onBack}
              aria-label={t("backToConversations")}
              className="flex h-9 w-9 flex-shrink-0 items-center justify-center rounded-md text-muted-foreground hover:bg-muted hover:text-foreground lg:hidden"
            >
              <ArrowLeft className="h-5 w-5" />
            </button>
          )}
          <div className="flex h-9 w-9 flex-shrink-0 items-center justify-center rounded-full bg-muted text-sm font-medium text-foreground">
            {displayName.charAt(0).toUpperCase()}
          </div>
          <div className="min-w-0">
            <h2 className="truncate text-sm font-semibold text-foreground">{displayName}</h2>
            <p className="truncate text-xs text-muted-foreground"><ContactPhoneLine contact={contact} /></p>
          </div>
          {/* Session timer badge — hidden on the narrowest phones so
              the name + back arrow keep their room. */}
          <Badge
            variant="outline"
            className={cn(
              "ml-1 hidden gap-1 border-border text-[10px] sm:inline-flex sm:ml-2",
              sessionInfo.expired ? "text-red-400" : "text-primary"
            )}
          >
            <Clock className="h-3 w-3" />
            {/* Same Meta free-window countdown as the sidebar "ORIGEN DEL CLIENTE" (display only: with an active Meta window it is shown even after the 24h session expired; sessionInfo.expired still drives every rule). */}
            {fepWindow.kind === "countdown"
              ? tTimer("fepRemaining", { time: formatRemaining(fepWindow.remainingMs) })
              : sessionInfo.remaining}
          </Badge>
        </div>

        <div className="flex min-w-0 flex-wrap items-center justify-end gap-2">
          <CallingPanel conversation={conversation} contact={contact} />
          {/* Contact-panel toggle — desktop only. The contact sidebar
              eats a chunk of horizontal width that crowds the thread on
              smaller laptops; this lets agents reclaim it when they just
              want to read and reply. Hidden on mobile, where the sidebar
              never renders as a permanent panel anyway. Issue #258. */}
          {onToggleContactPanel && (
            <button
              type="button"
              onClick={onToggleContactPanel}
              aria-label={
                contactPanelOpen ? t("hideContactPanel") : t("showContactPanel")
              }
              title={contactPanelOpen ? t("hideContact") : t("showContact")}
              aria-pressed={contactPanelOpen}
              className={cn(
                "hidden h-7 w-7 items-center justify-center rounded-md transition-colors hover:bg-muted hover:text-foreground lg:inline-flex",
                contactPanelOpen ? "text-primary" : "text-muted-foreground",
              )}
            >
              {contactPanelOpen ? (
                <PanelRightClose className="h-4 w-4" />
              ) : (
                <PanelRightOpen className="h-4 w-4" />
              )}
            </button>
          )}

          {/* Manual refresh — forces a refetch of the messages + the
              conversation list (the parent bumps its resyncToken). Useful
              when realtime missed an event or the agent just wants to be
              sure nothing's stale. Only rendered when the parent wires
              up `onRefresh`. */}
          {onRefresh && (
            <button
              type="button"
              onClick={handleRefreshClick}
              disabled={isRefreshing}
              aria-label={t("refreshConversation")}
              title={t("refresh")}
              className={cn(
                "inline-flex h-7 w-7 items-center justify-center rounded-md text-muted-foreground transition-colors hover:bg-muted hover:text-foreground disabled:opacity-60",
              )}
            >
              <RefreshCw
                className={cn("h-3.5 w-3.5", isRefreshing && "animate-spin")}
              />
            </button>
          )}

          {canStartFlow && <FollowUpStopButton contactId={conversation.contact_id} refreshKey={messages.length} />}
          {/* Start Flow — P0 manual dispatch from the Inbox. A customer
              may arrive via an ad/link tied to a commercial Flow but
              type something the keyword trigger doesn't match; this
              lets an agent pick+start the right Flow by hand. Gated by
              the same capability as sending a message (viewers can't),
              and disabled outside the 24h service window — the server
              enforces that independently regardless of this hint. */}
          {canStartFlow && (
            <button
              type="button"
              onClick={() => setFlowPickerOpen(true)}
              disabled={sessionInfo.expired}
              title={
                sessionInfo.expired ? t("startFlowDisabledHint") : t("startFlow")
              }
              className={cn(
                "inline-flex h-7 items-center justify-center gap-1 rounded-md px-2 text-xs text-muted-foreground transition-colors hover:bg-muted hover:text-foreground disabled:cursor-not-allowed disabled:opacity-50 disabled:hover:bg-transparent",
              )}
            >
              <Zap className="h-3.5 w-3.5" />
              <span className="hidden sm:inline">{t("startFlow")}</span>
            </button>
          )}

          {/* Block contact — P0 internal WACRM block (NOT WhatsApp/Meta's
              native block). Hidden once already blocked: this view is
              only reachable for a blocked contact via history/contact
              detail, where unblocking happens from the Blocked Contacts
              screen, not here. Real enforcement is entirely server-side
              (POST /api/contacts/[id]/block + every send/Flow/
              Automation/AI path) — this button is only the affordance. */}
          {canBlockContact && !contact.blocked && (
            <button
              type="button"
              onClick={() => setBlockDialogOpen(true)}
              title={t("blockContact")}
              className="inline-flex h-7 items-center justify-center gap-1 rounded-md px-2 text-xs text-muted-foreground transition-colors hover:bg-red-500/10 hover:text-red-400"
            >
              <Ban className="h-3.5 w-3.5" />
              <span className="hidden sm:inline">{t("blockContact")}</span>
            </button>
          )}

          {/* Status dropdown */}
          <DropdownMenu>
            <DropdownMenuTrigger className={cn(
                  "inline-flex items-center justify-center h-7 gap-1 px-2 text-xs rounded-md hover:bg-muted",
                  currentStatus?.color ?? "text-muted-foreground"
                )}>
                {currentStatus ? t(`status${currentStatus.label}`) : t("status")}
                <ChevronDown className="h-3 w-3" />
            </DropdownMenuTrigger>
            <DropdownMenuContent
              align="end"
              className="border-border bg-popover"
            >
              {STATUS_OPTIONS.map((opt) => (
                <DropdownMenuItem
                  key={opt.value}
                  onClick={() => handleStatusChange(opt.value)}
                  className={cn("text-sm", opt.color)}
                >
                  {t(`status${opt.label}`)}
                </DropdownMenuItem>
              ))}
            </DropdownMenuContent>
          </DropdownMenu>

          {/* Assign dropdown */}
          {showAssignment && (
          <DropdownMenu>
            <DropdownMenuTrigger
              className={cn(
                "inline-flex items-center justify-center h-7 gap-1 px-2 text-xs rounded-md hover:bg-muted",
                assignedAgentId ? "text-primary" : "text-muted-foreground"
              )}
            >
              <UserPlus className="h-3 w-3" />
              <span className="hidden sm:inline">{assignLabel}</span>
              <ChevronDown className="h-3 w-3" />
            </DropdownMenuTrigger>
            <DropdownMenuContent
              align="end"
              className="border-border bg-popover"
            >
              {assignable.length === 0 ? (
                <DropdownMenuItem disabled className="text-sm text-muted-foreground">
                  {t("noTeammates")}
                </DropdownMenuItem>
              ) : (
                assignable.map((p) => {
                  const isSelected = p.user_id === assignedAgentId;
                  const presence = getPresence(p.user_id);
                  return (
                    <DropdownMenuItem
                      key={p.id}
                      onClick={() => handleAssignChange(p.user_id)}
                      className={cn(
                        "text-sm",
                        isSelected ? "text-primary" : "text-popover-foreground"
                      )}
                    >
                      <PresenceDot
                        status={presence}
                        label={presenceLabel(
                          presence,
                          getRow(p.user_id)?.last_seen_at ?? null,
                          now
                        )}
                        className="mr-2"
                      />
                      <span className="flex-1">
                        {p.full_name}
                        {p.user_id === user?.id ? t("me") : ""}
                      </span>
                      {isSelected && <Check className="ml-2 h-3 w-3" />}
                    </DropdownMenuItem>
                  );
                })
              )}
              {assignedAgentId && (
                <>
                  <DropdownMenuSeparator className="bg-border" />
                  <DropdownMenuItem
                    onClick={() => handleAssignChange(null)}
                    className="text-sm text-muted-foreground"
                  >
                    {t("unassign")}
                  </DropdownMenuItem>
                </>
              )}
            </DropdownMenuContent>
          </DropdownMenu>
          )}
        </div>
      </div>

      {/* Messages Area */}
      <div
        ref={scrollRef}
        onScroll={handleThreadScroll}
        className="flex-1 overflow-y-auto px-4 py-4"
      >
        <div ref={scrollContentRef}>
          {hasMoreOlder && messages.length > 0 && (
            <div className="flex justify-center pb-3">
              <button
                type="button"
                onClick={() => void loadOlder()}
                disabled={loadingOlder}
                className="rounded-full bg-muted px-3 py-1 text-[11px] font-medium text-muted-foreground hover:bg-muted/80 disabled:opacity-60"
              >
                {loadingOlder ? t("loadingEarlierMessages") : t("loadEarlierMessages")}
              </button>
            </div>
          )}
          {loading && messages.length === 0 ? (
            <div className="flex items-center justify-center py-12">
              <div className="h-5 w-5 animate-spin rounded-full border-2 border-primary border-t-transparent" />
            </div>
          ) : messages.length === 0 ? (
            <div className="flex flex-col items-center justify-center py-12">
              <p className="text-sm text-muted-foreground">{t("noMessagesYet")}</p>
              <p className="text-xs text-muted-foreground">
                {t("sendTemplateHint")}
              </p>
            </div>
          ) : (
            <div className="space-y-4">
            {messageGroups.map((group) => (
              <div key={group.date}>
                {/* Date separator */}
                <div className="mb-4 flex items-center justify-center">
                  <span className="rounded-full bg-muted px-3 py-1 text-[10px] font-medium text-muted-foreground">
                    {formatDateSeparator(group.date, t, dateFnsLocale)}
                  </span>
                </div>
                {/* Messages */}
                <div className="space-y-2">
                  {group.messages.map((msg) => {
                    const parent = msg.reply_to_message_id
                      ? messagesById.get(msg.reply_to_message_id)
                      : null;
                    const reply = parent
                      ? {
                          id: parent.id,
                          authorLabel:
                            parent.sender_type === "agent" || parent.sender_type === "bot"
                              ? t("me") 
                              : contactLabel(contact, "Unknown"),
                          preview: buildReplyPreview(parent, tQuote),
                          contentType: parent.content_type,
                          mediaUrl: parent.media_url,
                        }
                      : null;
                    const msgReactions = reactionsByMessageId.get(msg.id);
                    // Toggle is computed at the call site — `msgReactions`
                    // and `user?.id` are already in scope, no extra hook.
                    const handlePillToggle = (emoji: string) => {
                      const own = msgReactions?.find(
                        (r) =>
                          r.actor_type === "agent" &&
                          r.actor_id === user?.id,
                      );
                      const next = own?.emoji === emoji ? "" : emoji;
                      void postReaction(msg.id, next);
                    };
                    return (
                      <MessageActions
                        key={msg.id}
                        message={msg}
                        onReply={() => handleStartReply(msg)}
                        onReact={(emoji) => {
                          if (emoji) void postReaction(msg.id, emoji);
                        }}
                      >
                        <MessageBubble
                          message={msg}
                          author={msg.sender_type === "agent" ? (() => {
                            const profile = msg.sender_id ? profilesByUserId.get(msg.sender_id) : null;
                            const fullName = msg.sender_name_snapshot ?? profile?.full_name;
                            const avatarUrl = msg.sender_avatar_url_snapshot ?? profile?.avatar_url;
                            return fullName ? { fullName, avatarUrl } : null;
                          })() : null}
                          reply={reply}
                          reactions={msgReactions}
                          currentUserId={user?.id}
                          onToggleReaction={handlePillToggle}
                          onOpenMedia={handleMediaChange}
                          onOpenReplyMedia={
                            reply && mediaGalleryMessageIds.has(reply.id)
                              ? handleMediaChange
                              : undefined
                          }
                        />
                      </MessageActions>
                    );
                  })}
                </div>
              </div>
            ))}
            </div>
          )}
        </div>
      </div>

      {/* Blocked-contact banner — reachable when this conversation is
          opened via history/contact-detail rather than the normal
          Inbox list (which already excludes blocked contacts at the
          query layer). Purely informational: the composer below is
          already disabled, and send-message.ts is the real
          enforcement regardless of what renders here. */}
      {contact.blocked && (
        <div className="flex items-center gap-2 border-t border-red-500/20 bg-red-500/10 px-4 py-2">
          <Ban className="h-3.5 w-3.5 shrink-0 text-red-400" />
          <p className="text-xs text-red-400">{t("blockedBanner")}</p>
        </div>
      )}

      {/* AI auto-reply banner — take over an active bot, or resume it
          after a handoff. Renders nothing unless the account has
          auto-reply configured. */}
      <AiThreadBanner
        conversationId={conversation.id}
        disabled={conversation.ai_autoreply_disabled ?? false}
        handoffSummary={conversation.ai_handoff_summary}
        assignedAgentId={assignedAgentId}
        currentUserId={user?.id}
        onChange={(patch) => {
          if ("assigned_agent_id" in patch) {
            onAssignChange(conversation.id, patch.assigned_agent_id ?? null);
          }
        }}
      />

      {/* Composer */}
      <MessageComposer
        conversationId={conversation.id}
        sessionExpired={sessionInfo.expired}
        contactBlocked={contact.blocked ?? false}
        onSend={handleSend}
        onSendMedia={handleSendMedia}
        onSendInteractive={handleSendInteractive}
        onOpenTemplates={handleOpenTemplates}
        replyTo={replyTo}
        onClearReply={() => setReplyTo(null)}
        onOpenReplyMedia={
          replyTo && mediaGalleryMessageIds.has(replyTo.id)
            ? handleMediaChange
            : undefined
        }
      />

      <TemplatePicker
        open={templateModalOpen}
        onOpenChange={setTemplateModalOpen}
        onSelect={handleSendTemplate}
      />

      <FlowStartPicker
        open={flowPickerOpen}
        onOpenChange={setFlowPickerOpen}
        conversationId={conversation.id}
        contactDisplayName={contactDisplayName}
        onStarted={onRefresh}
      />

      <Dialog
        open={blockDialogOpen}
        onOpenChange={(next) => !blocking && setBlockDialogOpen(next)}
      >
        <DialogContent className="sm:max-w-md">
          <DialogHeader>
            <DialogTitle>{t("blockContactConfirmTitle")}</DialogTitle>
            <DialogDescription>
              {t("blockContactConfirmDescription")}
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button
              type="button"
              variant="outline"
              onClick={() => setBlockDialogOpen(false)}
              disabled={blocking}
            >
              {t("blockContactCancel")}
            </Button>
            <Button
              type="button"
              variant="destructive"
              onClick={handleBlockContact}
              disabled={blocking}
            >
              {blocking ? t("blockContactBlocking") : t("blockContactConfirm")}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      {/* Full-size viewer for the thread's images/videos. Renders nothing
          until a bubble opens it. */}
      <MediaLightbox
        items={mediaGallery}
        activeId={mediaMessageId}
        onActiveIdChange={handleMediaChange}
        contactLabel={contactDisplayName}
      />
    </div>
  );
}
