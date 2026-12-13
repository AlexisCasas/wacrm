// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ReactNode } from "react";
import { useState } from "react";

import { MessageThread } from "./message-thread";
import { formatRemaining } from "@/lib/whatsapp/fep-window";
import type { Contact, Conversation, Message } from "@/types";

const h = vi.hoisted(() => {
  let resolveMessages: (value: { data: Message[]; error: null }) => void;
  let resolveOlder: (value: { data: Message[]; error: null }) => void;
  return {
    // The "load earlier messages" query (the one carrying an `or` cursor filter) resolves independently of the latest-page query.
    olderFetch: new Promise<{ data: Message[]; error: null }>((resolve) => {
      resolveOlder = resolve;
    }),
    resolveOlder: (rows: Message[]) => resolveOlder({ data: rows, error: null }),
    olderQueries: [] as string[],
    messageFetch: new Promise<{ data: Message[]; error: null }>((resolve) => {
      resolveMessages = resolve;
    }),
    resolveMessages: (rows: Message[]) => resolveMessages({ data: rows, error: null }),
    // Replace only the latest-page fetch, leaving a pending older-page request in flight.
    resetLatestFetch() {
      this.messageFetch = new Promise<{ data: Message[]; error: null }>((resolve) => {
        resolveMessages = resolve;
      });
      this.resolveMessages = (rows: Message[]) => resolveMessages({ data: rows, error: null });
    },
    resetMessageFetch() {
      this.olderQueries.length = 0;
      this.olderFetch = new Promise<{ data: Message[]; error: null }>((resolve) => {
        resolveOlder = resolve;
      });
      this.resolveOlder = (rows: Message[]) => resolveOlder({ data: rows, error: null });
      this.messageFetch = new Promise<{ data: Message[]; error: null }>((resolve) => {
        resolveMessages = resolve;
      });
      this.resolveMessages = (rows: Message[]) => resolveMessages({ data: rows, error: null });
    },
  };
});

const resizeObservers: Array<() => void> = [];

vi.mock("next-intl", () => ({
  useTranslations: () => (key: string, params?: { time?: string }) => (params?.time ? `${key}:${params.time}` : key),
  useLocale: () => "en",
}));
const fepHook = vi.hoisted(() => ({ fepWindow: { kind: "none" } as { kind: string; remainingMs?: number; endingSoon?: boolean } }));
vi.mock("@/hooks/use-contact-fep-window", () => ({ useContactFepWindow: () => ({ state: null, fepWindow: fepHook.fepWindow }) }));
vi.mock("@/hooks/use-auth", () => ({ useAuth: () => ({ user: { id: "agent-1" } }) }));
vi.mock("@/hooks/use-can", () => ({ useCan: () => false }));
vi.mock("@/hooks/use-presence", () => ({
  usePresence: () => ({ getPresence: () => "offline", getRow: () => null, now: new Date() }),
}));
vi.mock("@/components/presence/presence-dot", () => ({ PresenceDot: () => null }));
vi.mock("@/lib/presence", () => ({ presenceLabel: () => "offline" }));
vi.mock("@/lib/media/gallery", () => ({
  collectMediaGallery: (messages: Message[]) =>
    messages
      .filter((message) =>
        (message.content_type === "image" || message.content_type === "video") &&
        message.media_url,
      )
      .map((message) => ({ messageId: message.id })),
}));
vi.mock("@/lib/storage/upload-media", () => ({
  CHAT_MEDIA_BUCKET: "chat-media",
  deleteAccountMedia: vi.fn(),
}));
vi.mock("@/lib/whatsapp/template-body", () => ({ renderTemplateBody: () => "template" }));
vi.mock("./reply-quote", () => ({ buildReplyPreview: () => "reply" }));
vi.mock("sonner", () => ({ toast: { error: vi.fn(), success: vi.fn() } }));
vi.mock("./message-bubble", () => ({
  MessageBubble: ({ message, author, reply, onOpenReplyMedia }: { message: Message; author?: { fullName: string } | null; reply?: { id: string; mediaUrl?: string; contentType?: string } | null; onOpenReplyMedia?: (id: string) => void }) => (
    <div>
      {message.id}
      {author && <span data-testid={`author-${message.id}`}>{author.fullName}</span>}
      {reply && <span data-testid={`reply-${message.id}`}>{`${reply.contentType}:${reply.mediaUrl}`}</span>}
      {reply && onOpenReplyMedia && <button onClick={() => onOpenReplyMedia(reply.id)}>{`open-reply-${message.id}`}</button>}
    </div>
  ),
}));
vi.mock("./message-actions", () => ({
  MessageActions: ({ children, message, onReply }: { children: ReactNode; message: Message; onReply: () => void }) => (
    <>
      <button onClick={onReply}>{`reply-${message.id}`}</button>
      {children}
    </>
  ),
}));
vi.mock("./message-composer", () => ({
  CHAT_MEDIA_BUCKET: "chat-media",
  MessageComposer: ({
    onSend,
    onSendMedia,
    onSendInteractive,
    onOpenTemplates,
    replyTo,
    sessionExpired,
  }: {
    sessionExpired?: boolean;
    onSend: (text: string) => void;
    onSendMedia: (payload: { kind: "image"; mediaUrl: string; path: string }) => void;
    onSendInteractive: (payload: { body: string }) => void;
    onOpenTemplates: () => void;
    replyTo?: { contentType?: string; mediaUrl?: string } | null;
  }) => (
    <>
      <button onClick={() => onSend("outbound")}>send-text</button>
      <button onClick={() => onSendMedia({ kind: "image", mediaUrl: "https://media.test/image", path: "image" })}>send-media</button>
      <button onClick={() => onSendInteractive({ body: "interactive" })}>send-interactive</button>
      <button onClick={onOpenTemplates}>open-template</button>
      <span data-testid="composer-session-expired">{String(sessionExpired)}</span>
      {replyTo && <span data-testid="composer-reply-media">{`${replyTo.contentType}:${replyTo.mediaUrl}`}</span>}
    </>
  ),
}));
vi.mock("./template-picker", () => ({
  TemplatePicker: ({ open, onSelect }: { open: boolean; onSelect: (template: { name: string; language: string; body_text: string; header_type?: "image" }, values: { body: string[]; headerMediaUrl?: string; headerMediaPath?: string }) => void }) =>
    open ? (
      <>
        <button onClick={() => onSelect({ name: "welcome", language: "en", body_text: "hello" }, { body: [] })}>send-template</button>
        <button onClick={() => onSelect({ name: "foto_derivacion_pedido", language: "es", body_text: "Evidencia", header_type: "image" }, { body: [], headerMediaUrl: "https://storage.test/storage/v1/object/public/chat-media/account-a/template-headers/evidence.jpg", headerMediaPath: "account-a/template-headers/evidence.jpg" })}>send-photo-template</button>
      </>
    ) : null,
}));
vi.mock("./ai-thread-banner", () => ({ AiThreadBanner: () => null }));
vi.mock("./flow-start-picker", () => ({ FlowStartPicker: () => null }));
vi.mock("./media-lightbox", () => ({
  MediaLightbox: ({ activeId }: { activeId: string | null }) => <span data-testid="lightbox-active-id">{activeId}</span>,
}));
vi.mock("@/components/ui/badge", () => ({ Badge: ({ children }: { children: ReactNode }) => <>{children}</> }));
vi.mock("@/components/ui/button", () => ({ Button: ({ children }: { children: ReactNode }) => <button>{children}</button> }));
vi.mock("@/components/ui/dialog", () => ({
  Dialog: ({ children }: { children: ReactNode }) => <>{children}</>,
  DialogContent: ({ children }: { children: ReactNode }) => <>{children}</>,
  DialogHeader: ({ children }: { children: ReactNode }) => <>{children}</>,
  DialogTitle: ({ children }: { children: ReactNode }) => <>{children}</>,
  DialogDescription: ({ children }: { children: ReactNode }) => <>{children}</>,
  DialogFooter: ({ children }: { children: ReactNode }) => <>{children}</>,
}));
vi.mock("@/components/ui/dropdown-menu", () => ({
  DropdownMenu: ({ children }: { children: ReactNode }) => <>{children}</>,
  DropdownMenuContent: ({ children }: { children: ReactNode }) => <>{children}</>,
  DropdownMenuItem: ({ children }: { children: ReactNode }) => <>{children}</>,
  DropdownMenuSeparator: () => null,
  DropdownMenuTrigger: ({ children }: { children: React.ReactNode }) => <>{children}</>,
}));
vi.mock("@/lib/supabase/client", () => ({
  createClient: () => {
    const result = Promise.resolve({ data: [], error: null });
    return {
      from: (table: string) => {
        // Messages queries are chained (select/eq/or/order/order/limit) and awaited at the end: thenable builder.
        let older = false;
        const messages: {
          or: (filter: string) => typeof messages;
          order: () => typeof messages;
          limit: () => typeof messages;
          then: (resolve: (value: unknown) => unknown, reject?: (reason: unknown) => unknown) => Promise<unknown>;
        } = {
          or: (filter: string) => { older = true; h.olderQueries.push(filter); return messages; },
          order: () => messages,
          limit: () => messages,
          then: (resolve, reject) => (older ? h.olderFetch : h.messageFetch).then(resolve, reject),
        };
        const builder = {
          select: () => builder,
          eq: () => builder,
          update: () => builder,
          order: () => (table === "messages" ? messages : result),
          or: (filter: string) => (table === "messages" ? messages.or(filter) : result),
          then: result.then.bind(result),
        };
        return builder;
      },
      channel: () => ({ on: () => ({ on: () => ({ on: () => ({ subscribe: () => ({}) }) }) }) }),
      removeChannel: vi.fn(),
    };
  },
}));

const contact: Contact = {
  id: "contact-a",
  account_id: "account-1",
  user_id: "agent-1",
  name: "Ada",
  phone: "+15550000000",
  created_at: "2026-01-01T00:00:00Z",
  updated_at: "2026-01-01T00:00:00Z",
};

function conversation(id = "conversation-a"): Conversation {
  return {
    id,
    user_id: "agent-1",
    contact_id: contact.id,
    status: "open",
    unread_count: 0,
    created_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
    last_message_at: "2026-01-01T00:00:00Z",
  };
}

// Each message gets a later timestamp than the previous one, so chronological order == creation order (as in production, where the
// thread is ordered by created_at).
let messageClock = 0;

function message(id: string, conversationId = "conversation-a"): Message {
  messageClock += 1;
  return {
    id,
    conversation_id: conversationId,
    sender_type: "customer",
    content_type: "text",
    content_text: id,
    status: "sent",
    created_at: new Date(Date.UTC(2026, 0, 1, 0, 0, 0) + messageClock * 1000).toISOString(),
  };
}

function threadProps(messages: Message[], activeConversation = conversation()) {
  return {
    conversation: activeConversation,
    contact,
    messages,
    onMessagesLoaded: vi.fn(),
    onNewMessage: vi.fn(),
    onMessageActivityFailed: vi.fn(),
    onMessageActivityConfirmed: vi.fn(),
    onUpdateMessage: vi.fn(),
    onStatusChange: vi.fn(),
    onAssignChange: vi.fn(),
  };
}

function ThreadHarness({ initialMessages }: { initialMessages: Message[] }) {
  const [threadMessages, setThreadMessages] = useState(initialMessages);
  const props = threadProps(threadMessages);
  return (
    <>
      <MessageThread
        {...props}
        onMessagesLoaded={setThreadMessages}
        onNewMessage={(next) => setThreadMessages((current) => [...current, next])}
        onUpdateMessage={(id, updates) => setThreadMessages((current) => current.map((currentMessage) => currentMessage.id === id ? { ...currentMessage, ...updates } : currentMessage))}
      />
      <button
        onClick={() =>
          setThreadMessages((current) => {
            const temporary = current.find((currentMessage) => currentMessage.id.startsWith("temp-"));
            return temporary
              ? [
                  ...current.filter((currentMessage) => currentMessage.id !== temporary.id),
                  { ...temporary, id: "persisted-replacement", status: "sent" },
                ]
              : current;
          })
        }
      >
        replace-temporary
      </button>
    </>
  );
}

function ConversationSwitchHarness({ initialMessages }: { initialMessages: Message[] }) {
  const conversationA = conversation();
  const conversationB = conversation("conversation-b");
  const [activeConversation, setActiveConversation] = useState(conversationA);
  const [threadMessages, setThreadMessages] = useState(initialMessages);
  const props = threadProps(threadMessages, activeConversation);
  return (
    <>
      <button
        onClick={() => {
          setActiveConversation(conversationB);
          setThreadMessages([]);
        }}
      >
        switch-to-b
      </button>
      <MessageThread
        {...props}
        onMessagesLoaded={setThreadMessages}
        onNewMessage={(next) => setThreadMessages((current) => [...current, next])}
      />
    </>
  );
}

function ResyncHarness({ initialMessages }: { initialMessages: Message[] }) {
  const [threadMessages, setThreadMessages] = useState(initialMessages);
  const [resyncToken, setResyncToken] = useState(0);
  const props = threadProps(threadMessages);
  return (
    <>
      <button onClick={() => setResyncToken((current) => current + 1)}>resync</button>
      <MessageThread
        {...props}
        resyncToken={resyncToken}
        onMessagesLoaded={setThreadMessages}
      />
    </>
  );
}

function attachScrollMetrics(element: HTMLElement, scrollHeight = 1_000, clientHeight = 200) {
  let top = 0;
  let height = scrollHeight;
  Object.defineProperties(element, {
    scrollHeight: { configurable: true, get: () => height },
    clientHeight: { configurable: true, get: () => clientHeight },
    scrollTop: { configurable: true, get: () => top, set: (next: number) => { top = next; } },
  });
  return { setHeight: (next: number) => { height = next; } };
}

afterEach(cleanup);
beforeEach(() => {
  h.resetMessageFetch();
  resizeObservers.length = 0;
  class TestResizeObserver {
    constructor(private readonly callback: () => void) {
      resizeObservers.push(callback);
    }
    observe() {}
    disconnect() {}
  }
  vi.stubGlobal("ResizeObserver", TestResizeObserver);
});

describe("MessageThread scroll follow", () => {
  it("uses an immutable author snapshot when the profile is no longer available", async () => {
    const authored = {
      ...message("historical-agent"),
      sender_type: "agent" as const,
      sender_id: undefined,
      sender_name_snapshot: "Asesora eliminada",
    };
    const view = render(<MessageThread {...threadProps([authored])} />);
    attachScrollMetrics(view.container.querySelector<HTMLElement>(".overflow-y-auto")!);
    await act(async () => h.resolveMessages([authored]));
    expect(screen.getByTestId("author-historical-agent")).toHaveTextContent("Asesora eliminada");
  });

  it("keeps an image parent's visual metadata in the bubble quote and composer reply", async () => {
    const parent = {
      ...message("parent-image"),
      sender_type: "agent" as const,
      content_type: "image" as const,
      content_text: "Promo S/299",
      media_url: "https://cdn.test/parent.jpg",
    };
    const child = {
      ...message("child-reply"),
      reply_to_message_id: parent.id,
    };
    const view = render(<MessageThread {...threadProps([parent, child])} />);
    attachScrollMetrics(view.container.querySelector<HTMLElement>(".overflow-y-auto")!);
    await act(async () => h.resolveMessages([parent, child]));

    expect(screen.getByTestId("reply-child-reply")).toHaveTextContent("image:https://cdn.test/parent.jpg");
    fireEvent.click(screen.getByText("reply-parent-image"));
    expect(screen.getByTestId("composer-reply-media")).toHaveTextContent("image:https://cdn.test/parent.jpg");
    fireEvent.click(screen.getByText("open-reply-child-reply"));
    expect(screen.getByTestId("lightbox-active-id")).toHaveTextContent("parent-image");
  });

  it("opens fetched history at bottom, but preserves a reader above when an inbound row arrives", async () => {
    const initial = [message("one"), message("two")];
    const props = threadProps(initial);
    const view = render(<MessageThread {...props} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    const metrics = attachScrollMetrics(scroll);

    await act(async () => h.resolveMessages(initial));
    expect(scroll.scrollTop).toBe(800);

    scroll.scrollTop = 120;
    fireEvent.scroll(scroll);
    metrics.setHeight(1_100);
    view.rerender(<MessageThread {...threadProps([...initial, message("inbound")])} />);
    expect(scroll.scrollTop).toBe(120);
  });

  it("follows an inbound row near bottom, while status-only and temp-to-persist updates do not force a reader upward", async () => {
    const initial = [message("temp-send")];
    const props = threadProps(initial);
    const view = render(<MessageThread {...props} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    const metrics = attachScrollMetrics(scroll);

    await act(async () => h.resolveMessages(initial));
    scroll.scrollTop = 700;
    fireEvent.scroll(scroll);
    metrics.setHeight(1_100);
    view.rerender(<MessageThread {...threadProps([...initial, message("inbound")])} />);
    expect(scroll.scrollTop).toBe(900);

    scroll.scrollTop = 120;
    fireEvent.scroll(scroll);
    metrics.setHeight(1_200);
    view.rerender(<MessageThread {...threadProps([{ ...message("persisted-send"), status: "sent" }])} />);
    expect(scroll.scrollTop).toBe(120);
  });

  it("preserves the exact position through a same-history resync", async () => {
    const initial = [message("one"), message("two")];
    const refetched = [{ ...initial[0], status: "read" as const, content_text: "updated" }, initial[1]];
    const view = render(<ResyncHarness initialMessages={initial} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    attachScrollMetrics(scroll);
    await act(async () => h.resolveMessages(initial));

    scroll.scrollTop = 120;
    fireEvent.scroll(scroll);
    h.resetMessageFetch();
    fireEvent.click(view.getByText("resync"));
    await act(async () => h.resolveMessages(refetched));
    expect(scroll.scrollTop).toBe(120);
  });

  it("keeps a reader above in place when a resync discovers a missed message", async () => {
    const initial = [message("one")];
    const missed = [...initial, message("missed")];
    const view = render(<ResyncHarness initialMessages={initial} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    const metrics = attachScrollMetrics(scroll);
    await act(async () => h.resolveMessages(initial));

    scroll.scrollTop = 120;
    fireEvent.scroll(scroll);
    metrics.setHeight(1_100);
    h.resetMessageFetch();
    fireEvent.click(view.getByText("resync"));
    await act(async () => h.resolveMessages(missed));
    expect(scroll.scrollTop).toBe(120);
  });

  it("keeps bottom when a resync discovers a missed message", async () => {
    const initial = [message("one")];
    const missed = [...initial, message("missed")];
    const view = render(<ResyncHarness initialMessages={initial} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    const metrics = attachScrollMetrics(scroll);
    await act(async () => h.resolveMessages(initial));

    scroll.scrollTop = 800;
    fireEvent.scroll(scroll);
    metrics.setHeight(1_100);
    h.resetMessageFetch();
    fireEvent.click(view.getByText("resync"));
    await act(async () => h.resolveMessages(missed));
    expect(scroll.scrollTop).toBe(900);
  });

  it("does not show A's rows while B is loading, then initializes B after B's rows render", async () => {
    const messagesA = [message("a-message")];
    const messagesB = [message("b-message", "conversation-b")];
    const view = render(<ConversationSwitchHarness initialMessages={messagesA} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    const metrics = attachScrollMetrics(scroll);
    await act(async () => h.resolveMessages(messagesA));

    h.resetMessageFetch();
    fireEvent.click(view.getByText("switch-to-b"));
    expect(view.queryByText("a-message")).not.toBeInTheDocument();
    expect(view.queryByText("b-message")).not.toBeInTheDocument();

    metrics.setHeight(1_400);
    scroll.scrollTop = 50;
    await act(async () => h.resolveMessages(messagesB));
    expect(view.getByText("b-message")).toBeInTheDocument();
    expect(scroll.scrollTop).toBe(1_200);
  });

  it("follows delayed media height only at bottom and starts a newly selected thread at bottom", async () => {
    const initial = [message("media")];
    const view = render(<MessageThread {...threadProps(initial)} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    const metrics = attachScrollMetrics(scroll);
    await act(async () => h.resolveMessages(initial));

    scroll.scrollTop = 120;
    fireEvent.scroll(scroll);
    metrics.setHeight(1_100);
    act(() => resizeObservers.forEach((callback) => callback()));
    expect(scroll.scrollTop).toBe(120);

    scroll.scrollTop = 900;
    fireEvent.scroll(scroll);
    metrics.setHeight(1_200);
    act(() => resizeObservers.forEach((callback) => callback()));
    expect(scroll.scrollTop).toBe(1_000);

    h.resetMessageFetch();
    const conversationB = conversation("conversation-b");
    const messagesB = [message("b-message", conversationB.id)];
    metrics.setHeight(1_400);
    scroll.scrollTop = 50;
    view.rerender(<MessageThread {...threadProps(messagesB, conversationB)} />);
    await act(async () => h.resolveMessages(messagesB));
    expect(scroll.scrollTop).toBe(1_200);
  });

  it("moves to bottom for optimistic text, media, interactive, and template sends", async () => {
    const initial = [message("initial")];
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue({ ok: true, json: async () => ({}) }));
    const view = render(<ThreadHarness initialMessages={initial} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    const metrics = attachScrollMetrics(scroll);
    await act(async () => h.resolveMessages(initial));

    for (const [button, height] of [["send-text", 1_100], ["send-media", 1_200], ["send-interactive", 1_300], ["open-template", 1_350]] as const) {
      scroll.scrollTop = 120;
      fireEvent.scroll(scroll);
      metrics.setHeight(height);
      await act(async () => fireEvent.click(view.getByText(button)));
      if (button === "open-template") {
        await act(async () => fireEvent.click(view.getByText("send-template")));
      }
      expect(scroll.scrollTop).toBe(height - 200);
    }
  });

  it("does not treat a persisted replacement as another message after the agent scrolls up", async () => {
    const initial = [message("initial")];
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue({ ok: true, json: async () => ({}) }));
    const view = render(<ThreadHarness initialMessages={initial} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    const metrics = attachScrollMetrics(scroll);
    await act(async () => h.resolveMessages(initial));

    await act(async () => fireEvent.click(view.getByText("send-text")));
    scroll.scrollTop = 120;
    fireEvent.scroll(scroll);
    metrics.setHeight(1_200);
    await act(async () => fireEvent.click(view.getByText("replace-temporary")));
    expect(scroll.scrollTop).toBe(120);
  });
});

describe("MessageThread session badge vs Meta free window", () => {
  afterEach(() => { fepHook.fepWindow = { kind: "none" }; });
  const recent = (): Message => ({ ...message("m-recent"), created_at: new Date(Date.now() - 60_000).toISOString() });

  it("shows the same time as the sidebar countdown (formatRemaining of the shared hook value)", async () => {
    fepHook.fepWindow = { kind: "countdown", remainingMs: (6 * 1440 + 23 * 60) * 60_000, endingSoon: false };
    render(<MessageThread {...threadProps([recent()])} />);
    expect(await screen.findByText("fepRemaining:6 d 23 h")).toBeTruthy();
    expect(screen.queryByText(/xhRemaining/)).toBeNull();
  });

  it("follows the countdown when the shared value changes", async () => {
    fepHook.fepWindow = { kind: "countdown", remainingMs: (6 * 1440 + 23 * 60) * 60_000, endingSoon: false };
    const { rerender } = render(<MessageThread {...threadProps([recent()])} />);
    expect(await screen.findByText("fepRemaining:6 d 23 h")).toBeTruthy();
    fepHook.fepWindow = { kind: "countdown", remainingMs: (6 * 1440 + 22 * 60) * 60_000, endingSoon: false };
    rerender(<MessageThread {...threadProps([recent()])} />);
    expect(await screen.findByText("fepRemaining:6 d 22 h")).toBeTruthy();
  });

  it("keeps the 24h label when there is no Meta countdown (none, confirmed or ended)", async () => {
    for (const kind of ["none", "free_confirmed", "ended"]) {
      cleanup();
      fepHook.fepWindow = { kind };
      render(<MessageThread {...threadProps([recent()])} />);
      expect(await screen.findByText(/xhRemaining|xmRemaining/)).toBeTruthy();
    }
  });

  it("24h session expired + active Meta window: badge shows the Meta time (same as the sidebar) while sending rules stay in expired mode", async () => {
    fepHook.fepWindow = { kind: "countdown", remainingMs: (2 * 1440 + 3 * 60) * 60_000, endingSoon: false };
    const old: Message = { ...message("m-old"), created_at: new Date(Date.now() - 30 * 3600_000).toISOString() };
    render(<MessageThread {...threadProps([old])} />);
    expect(await screen.findByText(`fepRemaining:${formatRemaining(fepHook.fepWindow.remainingMs!)}`)).toBeTruthy();
    expect(screen.getByText("fepRemaining:2 d 3 h")).toBeTruthy();
    expect(screen.queryByText("expired")).toBeNull();
    expect(screen.getByTestId("composer-session-expired").textContent).toBe("true");
  });

  it("24h session expired and NO active Meta window: keeps the previous 'expired' badge", async () => {
    for (const kind of ["none", "free_confirmed", "ended"]) {
      cleanup();
      fepHook.fepWindow = { kind };
      const old: Message = { ...message("m-old"), created_at: new Date(Date.now() - 30 * 3600_000).toISOString() };
      render(<MessageThread {...threadProps([old])} />);
      expect(await screen.findByText("expired")).toBeTruthy();
    }
  });

  it("composer stays enabled-mode (not expired) inside the 24h session with an active Meta window", async () => {
    fepHook.fepWindow = { kind: "countdown", remainingMs: 3 * 1440 * 60_000, endingSoon: false };
    render(<MessageThread {...threadProps([recent()])} />);
    expect(await screen.findByText("fepRemaining:3 d 0 h")).toBeTruthy();
    expect(screen.getByTestId("composer-session-expired").textContent).toBe("false");
  });
});

describe("windowed history (latest 100, page back, resync keeps loaded pages)", () => {
  // Chronological rows h-001 .. h-N (message() hands out increasing timestamps).
  const rows = (from: number, to: number): Message[] => Array.from({ length: to - from + 1 }, (_, i) => message(`h-${String(from + i).padStart(4, "0")}`));

  it("shows the load-earlier control only when the fetch reported more history, and never renders more than the 100-row page", async () => {
    const all = rows(1, 101); // the page query asks for 101 rows: a 101st row means "there is more behind"
    const view = render(<ResyncHarness initialMessages={[]} />);
    attachScrollMetrics(view.container.querySelector<HTMLElement>(".overflow-y-auto")!);
    await act(async () => h.resolveMessages([...all].reverse()));
    expect(view.getByText("loadEarlierMessages")).toBeInTheDocument();
    expect(view.queryByText("h-0001")).not.toBeInTheDocument(); // the 101st (oldest) row is the "has more" probe, not shown
    expect(view.getByText("h-0002")).toBeInTheDocument();
    expect(view.getByText("h-0101")).toBeInTheDocument();
  });

  it("no control for a short thread", async () => {
    const view = render(<ResyncHarness initialMessages={[]} />);
    await act(async () => h.resolveMessages(rows(1, 5)));
    expect(view.queryByText("loadEarlierMessages")).not.toBeInTheDocument();
  });

  it("loads the previous page with a (created_at,id) cursor and keeps the reader's exact position", async () => {
    const older = rows(1, 100);
    const latest = rows(101, 201); // 101 rows, newest first from the server (the oldest one is the "has more" probe)
    const view = render(<ResyncHarness initialMessages={[]} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    let top = 0;
    // The content grows by 3000px only once the older rows are actually in the DOM, i.e. after the anchor was captured.
    Object.defineProperties(scroll, {
      scrollHeight: { configurable: true, get: () => (view.queryByText("h-0001") ? 4_000 : 1_000) },
      clientHeight: { configurable: true, get: () => 200 },
      scrollTop: { configurable: true, get: () => top, set: (next: number) => { top = next; } },
    });
    await act(async () => h.resolveMessages([...latest].reverse()));

    scroll.scrollTop = 40;
    fireEvent.scroll(scroll); // near the top: the next page is requested by the scroll itself
    expect(h.olderQueries).toHaveLength(1);
    expect(h.olderQueries[0]).toContain('created_at.lt."');
    expect(h.olderQueries[0]).toContain('id.lt."h-0102"'); // cursor = oldest row shown (h-0101 was only the probe)

    await act(async () => h.resolveOlder(older));
    expect(view.getByText("h-0001")).toBeInTheDocument();
    expect(view.getByText("h-0201")).toBeInTheDocument();
    expect(scroll.scrollTop).toBe(40 + 3_000); // prepended content pushes the reader down by exactly its height
    expect(view.queryByText("loadEarlierMessages")).not.toBeInTheDocument(); // 100 rows < 101: the start of the thread
  });

  it("a resync after paging back keeps the older pages and picks up the missed recent message", async () => {
    const older = rows(1, 100);
    const latest = rows(101, 201);
    const view = render(<ResyncHarness initialMessages={[]} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    attachScrollMetrics(scroll);
    await act(async () => h.resolveMessages([...latest].reverse()));
    scroll.scrollTop = 20;
    fireEvent.scroll(scroll);
    await act(async () => h.resolveOlder(older));

    const missed = message("h-missed-latest");
    h.resetMessageFetch();
    fireEvent.click(view.getByText("resync"));
    // Server order (newest first), 100 rows: the missed message plus the newest 99 of the previous latest page.
    await act(async () => h.resolveMessages([missed, ...[...latest].reverse().slice(0, 99)]));
    expect(view.getByText("h-0001")).toBeInTheDocument(); // the older page survived the resync
    expect(view.getByText("h-0050")).toBeInTheDocument();
    expect(view.getByText("h-missed-latest")).toBeInTheDocument(); // and so did the newest message
  });

  it("discards a pending older page after resync detects a gap and rebuilds the window", async () => {
    const first = rows(1, 101);
    const view = render(<ResyncHarness initialMessages={[]} />);
    const scroll = view.container.querySelector<HTMLElement>(".overflow-y-auto")!;
    attachScrollMetrics(scroll);
    await act(async () => h.resolveMessages([...first].reverse()));
    scroll.scrollTop = 40;
    fireEvent.scroll(scroll);
    expect(h.olderQueries).toHaveLength(1);

    // The older request remains unresolved when a burst of 101 new messages
    // makes the latest-page resync drop the previous window as non-contiguous.
    const newer = rows(102, 202);
    h.resetLatestFetch();
    fireEvent.click(view.getByText("resync"));
    await act(async () => h.resolveMessages([...newer].reverse()));
    expect(view.getByText("h-0202")).toBeInTheDocument();
    expect(view.queryByText("h-0002")).not.toBeInTheDocument();

    // This late response must not reinsert rows behind the new window,
    // which would conceal a gap in the message history.
    await act(async () => h.resolveOlder(rows(1, 100)));
    expect(view.queryByText("h-0002")).not.toBeInTheDocument();
    expect(view.getByText("h-0202")).toBeInTheDocument();
  });

  it("a resync that finds a gap (more than a page of new messages) restarts the window instead of leaving a hole", async () => {
    const first = rows(1, 10);
    const burst = rows(11, 111);
    const view = render(<ResyncHarness initialMessages={[]} />);
    attachScrollMetrics(view.container.querySelector<HTMLElement>(".overflow-y-auto")!);
    await act(async () => h.resolveMessages(first));
    h.resetMessageFetch();
    fireEvent.click(view.getByText("resync"));
    await act(async () => h.resolveMessages([...burst].reverse()));
    expect(view.queryByText("h-0005")).not.toBeInTheDocument(); // old window dropped: no hole in the middle
    expect(view.getByText("h-0111")).toBeInTheDocument();
    expect(view.getByText("loadEarlierMessages")).toBeInTheDocument();
  });
});


describe("MessageThread manual template photo", () => {
  const photoUrl = "https://storage.test/storage/v1/object/public/chat-media/account-a/template-headers/evidence.jpg";

  it("keeps the chosen photo in the optimistic template and sends it only once", async () => {
    const props = threadProps([]);
    const fetchMock = vi.fn().mockResolvedValue({ ok: true, json: async () => ({ success: true }) });
    vi.stubGlobal("fetch", fetchMock);
    const view = render(<MessageThread {...props} />);
    attachScrollMetrics(view.container.querySelector<HTMLElement>(".overflow-y-auto")!);
    await act(async () => h.resolveMessages([]));
    await act(async () => fireEvent.click(view.getByText("open-template")));
    await act(async () => fireEvent.click(view.getByText("send-photo-template")));
    expect(props.onNewMessage).toHaveBeenCalledTimes(1);
    expect(props.onNewMessage).toHaveBeenCalledWith(expect.objectContaining({
      content_type: "template", status: "sending", media_url: photoUrl, template_name: "foto_derivacion_pedido",
    }));
    const sends = fetchMock.mock.calls.filter(([url]) => url === "/api/whatsapp/send");
    expect(sends).toHaveLength(1);
    expect(JSON.parse(sends[0][1].body)).toMatchObject({ template_message_params: { headerMediaUrl: photoUrl } });
    expect(props.onUpdateMessage).toHaveBeenCalledWith(expect.any(String), { status: "sent" });
  });

  it("removes the preview of a staged photo discarded after a pre-send refusal", async () => {
    const props = threadProps([]);
    vi.stubGlobal("fetch", vi.fn().mockResolvedValue({ ok: false, status: 400, json: async () => ({ error: "invalid image" }) }));
    const view = render(<MessageThread {...props} />);
    attachScrollMetrics(view.container.querySelector<HTMLElement>(".overflow-y-auto")!);
    await act(async () => h.resolveMessages([]));
    await act(async () => fireEvent.click(view.getByText("open-template")));
    await act(async () => fireEvent.click(view.getByText("send-photo-template")));
    expect(props.onUpdateMessage).toHaveBeenCalledWith(expect.any(String), { status: "failed" });
    expect(props.onUpdateMessage).toHaveBeenCalledWith(expect.any(String), { media_url: undefined });
  });
});
