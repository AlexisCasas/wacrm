// @vitest-environment jsdom
import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { render, screen, cleanup, fireEvent, waitFor, act } from "@testing-library/react";
import { useState } from "react";

import { ConversationList } from "./conversation-list";
import type { Conversation } from "@/types";

// ---------------------------------------------------------------------------
// Component-level coverage for the Inbox "Needs human attention" indicator
// and filter (this round's item C): the indicator must show only for a real
// handoff (disabled + a non-empty summary), never for a bare manual pause,
// and must not crowd out the existing unread badge. See
// needsHumanAttention() in src/lib/inbox/conversations.ts for the shared
// predicate this all builds on.
// ---------------------------------------------------------------------------

vi.mock("next-intl", () => ({
  // Identity translator — tests assert against the message KEY, not a
  // localized string, so this file doesn't need to duplicate en.json.
  useTranslations: () => (key: string) => key,
  // ConversationItem resolves a date-fns locale via useLocale() (see
  // src/lib/date-locale.ts) for its "time ago" label — fixed to 'en' so
  // this test doesn't depend on the app's default locale.
  useLocale: () => "en",
}));

// The list fetches its own copy of conversations + tags on mount via
// Supabase, then hands them back up through onConversationsLoaded — but
// what's actually RENDERED comes from the `conversations` prop, which the
// test controls directly. Most tests don't care about the tag catalog
// fetch's contents, so `h.tagsCatalog` defaults empty; the
// `tagCatalogVersion` describe block below overrides it per-test.
const h = vi.hoisted(() => ({
  tagsCatalog: [] as { id: string; name: string; color: string }[],
  tagsFetchCount: 0,
  paymentRows: [] as { conversation_id: string; expires_at: string }[],
  paymentReads: 0,
  paymentError: false,
  // Rows served by id (`.in("id", ...)`), as the payment-pending filter asks for them.
  byIdRows: [] as Conversation[],
  normalRows: [] as Conversation[],
  idRequests: [] as string[][],
  eqCalls: [] as [string, string, unknown][],
  contactSearchRows: [] as Conversation[],
  messageSearchRows: [] as Conversation[],
  searchedRanges: [] as { source: "contact" | "message"; from: number; to: number }[],
  contactSearchFilters: [] as string[],
  conversationOrderColumns: [] as string[],
  signals: [] as AbortSignal[],
}));

vi.mock("@/lib/supabase/client", () => ({
  createClient: () => ({
    rpc: () => ({
      abortSignal: () => Promise.resolve({
        data: null,
        error: { code: "PGRST202", message: "function does not exist" },
      }),
    }),
    from: (table: string) => {
      let source: "normal" | "contact" | "message" = "normal";
      let requestedIds: string[] | null = null;
      const builder = {
        select: () => builder,
        in: (column: string, values: string[]) => {
          if (table === "conversations" && column === "id") {
            requestedIds = values;
            h.idRequests.push(values);
          }
          return builder;
        },
        not: () => builder,
        gt: () => builder,
        eq: (column: string, value: unknown) => {
          h.eqCalls.push([table, column, value]);
          return builder;
        },
        order: (column: string) => {
          if (table === "conversations") h.conversationOrderColumns.push(column);
          return builder;
        },
        abortSignal: (signal: AbortSignal) => {
          h.signals.push(signal);
          return builder;
        },
        or: (filters: string) => {
          source = "contact";
          h.contactSearchFilters.push(filters);
          return builder;
        },
        ilike: () => {
          source = "message";
          return builder;
        },
        range: (from: number, to: number) => {
          if (table === "commercial_payment_pending") {
            h.paymentReads++;
            if (h.paymentError) return Promise.resolve({ data: null, error: { message: "boom" } });
            return Promise.resolve({ data: h.paymentRows.slice(from, to + 1), error: null });
          }
          if (requestedIds) {
            const wanted = new Set(requestedIds);
            return Promise.resolve({ data: h.byIdRows.filter((row) => wanted.has(row.id)).slice(from, to + 1), error: null });
          }
          // FIX 02: order-phone lookups (table order_confirmations) find nothing here.
          if (table === "order_confirmations") return Promise.resolve({ data: [], error: null });
          const rows = source === "contact" ? h.contactSearchRows : h.messageSearchRows;
          if (source !== "normal") h.searchedRanges.push({ source, from, to });
          return Promise.resolve({ data: rows.slice(from, to + 1), error: null });
        },
        then: (resolve: (result: unknown) => unknown) => {
          if (table === "tags") {
            h.tagsFetchCount++;
            return Promise.resolve({ data: h.tagsCatalog, error: null }).then(resolve);
          }
          return Promise.resolve({ data: table === "conversations" ? h.normalRows : [], error: null }).then(resolve);
        },
      };
      return builder;
    },
  }),
}));

beforeEach(() => {
  h.tagsCatalog = [];
  h.tagsFetchCount = 0;
  h.paymentRows = [];
  h.paymentReads = 0;
  h.paymentError = false;
  h.byIdRows = [];
  h.normalRows = [];
  h.idRequests = [];
  h.eqCalls = [];
  h.contactSearchRows = [];
  h.messageSearchRows = [];
  h.searchedRanges = [];
  h.contactSearchFilters = [];
  h.conversationOrderColumns = [];
  h.signals = [];
});

function contact(name: string) {
  return {
    id: `ct-${name}`,
    account_id: "acct-1",
    name,
    phone: "+15550000000",
    created_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
  } as Conversation["contact"];
}

function taggedContact(
  name: string,
  tags: NonNullable<Conversation["contact"]>["tags"],
): Conversation["contact"] {
  return { ...contact(name), tags } as Conversation["contact"];
}

function conv(overrides: Partial<Conversation>): Conversation {
  return {
    id: "conv-default",
    user_id: "u-1",
    contact_id: "ct-default",
    status: "open",
    unread_count: 0,
    created_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
    last_message_at: "2026-01-01T00:00:00Z",
    ...overrides,
  };
}

// A real handoff: disabled + a non-empty summary.
const HANDOFF_CONV = conv({
  id: "conv-handoff",
  contact_id: "ct-handoff",
  contact: contact("Handoff Person"),
  ai_autoreply_disabled: true,
  ai_handoff_summary: "🤖 AI agent handed off after 2 replies.",
  unread_count: 3,
  status: "open",
});

// A plain manual pause: disabled, but NO summary — must NOT count as a
// pending handoff.
const MANUAL_PAUSE_CONV = conv({
  id: "conv-manual-pause",
  contact_id: "ct-manual-pause",
  contact: contact("Manual Pause Person"),
  ai_autoreply_disabled: true,
  ai_handoff_summary: null,
  unread_count: 0,
  status: "pending",
});

// A normal, untouched conversation.
const NORMAL_CONV = conv({
  id: "conv-normal",
  contact_id: "ct-normal",
  contact: contact("Normal Person"),
  ai_autoreply_disabled: false,
  ai_handoff_summary: null,
  unread_count: 0,
  status: "closed",
});

function renderList(conversations: Conversation[], operationalRole: "commercial" | "supervisor" | "logistics" | null = null, accountRole: "owner" | "admin" | "agent" | "viewer" | null = null) {
  return render(
    <ConversationList
      accountId="acct-1"
      operationalRole={operationalRole}
      accountRole={accountRole}
      activeConversationId={null}
      onSelect={() => {}}
      conversations={conversations}
      onConversationsLoaded={() => {}}
    />,
  );
}

afterEach(() => {
  // vitest.config.ts doesn't set `test.globals: true`, so RTL's
  // automatic per-test cleanup never registers — do it explicitly.
  cleanup();
});

describe("ConversationList — account scoping", () => {
  it("scopes tag catalog reads to the current account", async () => {
    renderList([NORMAL_CONV]);
    await waitFor(() => expect(h.tagsFetchCount).toBe(1));
    expect(h.eqCalls).toContainEqual(["tags", "account_id", "acct-1"]);
    expect(h.eqCalls).toContainEqual(["conversations", "account_id", "acct-1"]);
  });
});

describe('ConversationList — "Needs human" indicator (test #17, #18)', () => {
  it("shows the Needs-human indicator for disabled=true + a non-empty handoffSummary", async () => {
    renderList([HANDOFF_CONV]);
    // The list starts in a loading state until its own (mocked, no-op)
    // fetch effect resolves — wait for the item to actually mount before
    // asserting on it.
    expect(await screen.findByTitle("needsHumanAttention")).toBeInTheDocument();
  });

  it("does NOT show the indicator for disabled=true with no summary (plain manual pause)", async () => {
    renderList([MANUAL_PAUSE_CONV]);
    expect(await screen.findByText("Manual Pause Person")).toBeInTheDocument();
    expect(screen.queryByTitle("needsHumanAttention")).not.toBeInTheDocument();
  });

  it("does NOT show the indicator for a normal, untouched conversation", async () => {
    renderList([NORMAL_CONV]);
    expect(await screen.findByText("Normal Person")).toBeInTheDocument();
    expect(screen.queryByTitle("needsHumanAttention")).not.toBeInTheDocument();
  });
});

describe("ConversationList — database-backed search", () => {
  it("finds a phone match after the first 1,000 contact matches", async () => {
    const firstThousand = Array.from({ length: 1_000 }, (_, index) =>
      conv({
        id: `conv-${index}`,
        contact_id: `ct-${index}`,
        contact: contact(`Other ${index}`),
      }),
    );
    const misael = conv({
      id: "conv-misael",
      contact_id: "ct-misael",
      contact: {
        ...contact("Misael"),
        phone: "51981629790",
        account_id: "acct-1",
      } as NonNullable<Conversation["contact"]>,
    });
    h.contactSearchRows = [...firstThousand, misael];
    const onConversationsLoaded = vi.fn();

    render(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[]}
        onConversationsLoaded={onConversationsLoaded}
      />,
    );
    await waitFor(() => expect(onConversationsLoaded).toHaveBeenCalled());

    fireEvent.change(screen.getByPlaceholderText("searchPlaceholder"), {
      target: { value: "981629790" },
    });

    await waitFor(() => {
      const latest = onConversationsLoaded.mock.calls.at(-1)?.[0] as Conversation[];
      expect(latest.some((conversation) => conversation.id === "conv-misael")).toBe(true);
    });
    expect(h.searchedRanges).toContainEqual({ source: "contact", from: 0, to: 999 });
    expect(h.searchedRanges).toContainEqual({ source: "contact", from: 1000, to: 1999 });
    expect(h.contactSearchFilters).toContain(
      'name.ilike."%981629790%",wa_username.ilike."%981629790%",phone_normalized.in.(51981629790,981629790)',
    );
    // A unique tie-breaker prevents OFFSET from losing rows when
    // thousands of conversations share last_message_at.
    expect(h.conversationOrderColumns).toContain("last_message_at");
    expect(h.conversationOrderColumns).toContain("id");
  });

  it("searches once per pause in typing, not once per keystroke", async () => {
    const onConversationsLoaded = vi.fn();
    render(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[]}
        onConversationsLoaded={onConversationsLoaded}
      />,
    );
    await waitFor(() => expect(onConversationsLoaded).toHaveBeenCalled());

    const box = screen.getByPlaceholderText("searchPlaceholder");
    for (const value of ["9", "98", "981", "9816"]) {
      fireEvent.change(box, { target: { value } });
    }

    await waitFor(() => expect(h.contactSearchFilters.length).toBeGreaterThan(0));
    // Let any (wrongly) pending extra searches show up before asserting.
    await new Promise((resolve) => setTimeout(resolve, 500));
    expect(h.contactSearchFilters).toEqual([
      'name.ilike."%9816%",wa_username.ilike."%9816%",phone.ilike."%9816%"',
    ]);
  });

  it("clearing the search box reloads the list without waiting for the pause", async () => {
    const onConversationsLoaded = vi.fn();
    render(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[]}
        onConversationsLoaded={onConversationsLoaded}
      />,
    );
    await waitFor(() => expect(onConversationsLoaded).toHaveBeenCalledTimes(1));
    const box = screen.getByPlaceholderText("searchPlaceholder");
    fireEvent.change(box, { target: { value: "981" } });
    await waitFor(() => expect(h.contactSearchFilters.length).toBe(1));
    await waitFor(() => expect(onConversationsLoaded).toHaveBeenCalledTimes(2));

    fireEvent.change(box, { target: { value: "" } });
    // Well under the debounce delay: the full list must already be loading.
    await waitFor(() => expect(onConversationsLoaded).toHaveBeenCalledTimes(3), { timeout: 200 });
  });

  it("cancels its in-flight requests when the list unmounts", async () => {
    const onConversationsLoaded = vi.fn();
    const { unmount } = render(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[]}
        onConversationsLoaded={onConversationsLoaded}
      />,
    );
    await waitFor(() => expect(onConversationsLoaded).toHaveBeenCalled());
    expect(h.signals.length).toBeGreaterThan(0);
    expect(h.signals.every((signal) => !signal.aborted)).toBe(true);

    unmount();
    expect(h.signals.every((signal) => signal.aborted)).toBe(true);
  });
});

describe('ConversationList — unread / Needs-human without status dot', () => {
  it("A: read/open renders no unread badge and no status dot", async () => {
    renderList([
      conv({
        ...NORMAL_CONV,
        id: "conv-read-open",
        contact: contact("Read Open"),
        unread_count: 0,
        status: "open",
      }),
    ]);
    expect(await screen.findByText("Read Open")).toBeInTheDocument();
    expect(screen.queryByTitle("open")).not.toBeInTheDocument();
    expect(screen.queryByTitle("needsHumanAttention")).not.toBeInTheDocument();
  });

  it("B: read/pending renders no status dot", async () => {
    renderList([
      conv({
        ...NORMAL_CONV,
        id: "conv-read-pending",
        contact: contact("Read Pending"),
        unread_count: 0,
        status: "pending",
      }),
    ]);
    expect(await screen.findByText("Read Pending")).toBeInTheDocument();
    expect(screen.queryByTitle("pending")).not.toBeInTheDocument();
  });

  it("C: unread badge renders without a status dot", async () => {
    renderList([
      conv({
        ...NORMAL_CONV,
        id: "conv-unread",
        contact: contact("Unread Person"),
        unread_count: 5,
        status: "pending",
      }),
    ]);
    expect(await screen.findByText("5")).toBeInTheDocument();
    expect(screen.queryByTitle("pending")).not.toBeInTheDocument();
    expect(screen.queryByTitle("needsHumanAttention")).not.toBeInTheDocument();
  });

  it("D: Needs-human and unread remain visible without a status dot", async () => {
    renderList([HANDOFF_CONV]);
    expect(await screen.findByTitle("needsHumanAttention")).toBeInTheDocument();
    expect(screen.getByText("3")).toBeInTheDocument();
    expect(screen.queryByTitle("open")).not.toBeInTheDocument();
  });
});

describe("ConversationList — compact tag badges (P3, no extra query)", () => {
  function tag(id: string, name: string, color = "#3b82f6") {
    return { id, name, color, account_id: "acct-1", user_id: "u-1", created_at: "2026-01-01T00:00:00Z" };
  }

  it("renders nothing extra when the contact has no tags", async () => {
    renderList([NORMAL_CONV]);
    await screen.findByText("Normal Person");
    expect(screen.queryByTitle("Favoritos")).not.toBeInTheDocument();
  });

  it("renders every tag as a chip when there are 2 or fewer", async () => {
    const conversation = conv({
      ...NORMAL_CONV,
      id: "conv-two-tags",
      contact: taggedContact("Two Tags Person", [tag("t1", "Favoritos"), tag("t2", "Pendiente")]),
    });
    renderList([conversation]);
    await screen.findByText("Two Tags Person");
    expect(screen.getByText("Favoritos")).toBeInTheDocument();
    expect(screen.getByText("Pendiente")).toBeInTheDocument();
    expect(screen.queryByText(/^\+\d+$/)).not.toBeInTheDocument();
  });

  it("collapses anything past the first 2 tags into a +N chip", async () => {
    const conversation = conv({
      ...NORMAL_CONV,
      id: "conv-many-tags",
      contact: taggedContact("Many Tags Person", [
        tag("t1", "Favoritos"),
        tag("t2", "Pendiente"),
        tag("t3", "Reclamo"),
        tag("t4", "Cliente frecuente"),
      ]),
    });
    renderList([conversation]);
    await screen.findByText("Many Tags Person");
    expect(screen.getByText("Favoritos")).toBeInTheDocument();
    expect(screen.getByText("Pendiente")).toBeInTheDocument();
    expect(screen.queryByText("Reclamo")).not.toBeInTheDocument();
    expect(screen.getByText("+2")).toBeInTheDocument();
  });

  it("badges never block the existing unread badge from rendering", async () => {
    const conversation = conv({
      ...HANDOFF_CONV,
      contact: taggedContact("Tagged Handoff", [tag("t1", "Favoritos")]),
    });
    renderList([conversation]);
    expect(await screen.findByTitle("needsHumanAttention")).toBeInTheDocument();
    expect(screen.getByText("3")).toBeInTheDocument(); // unread_count
    expect(screen.getByText("Favoritos")).toBeInTheDocument();
  });

  it("does not perform any additional Supabase query to render badges (mocked client only ever returns the empty catalog fetches)", async () => {
    // The module-level mock at the top of this file resolves every
    // `.from(...)` chain to `{ data: [], error: null }` — if badge
    // rendering required a NEW query shape this mock doesn't already
    // satisfy, the component would throw or hang instead of rendering.
    const conversation = conv({
      ...NORMAL_CONV,
      id: "conv-badge-no-query",
      contact: taggedContact("No Extra Query", [tag("t1", "Favoritos")]),
    });
    renderList([conversation]);
    expect(await screen.findByText("Favoritos")).toBeInTheDocument();
  });
});

describe('ConversationList — "Needs human" filter (test #19)', () => {
  it('selecting the "Needs human" filter shows only real handoffs', async () => {
    renderList([HANDOFF_CONV, MANUAL_PAUSE_CONV, NORMAL_CONV]);

    // All three visible under the default "all" filter.
    expect(await screen.findByText("Handoff Person")).toBeInTheDocument();
    expect(screen.getByText("Manual Pause Person")).toBeInTheDocument();
    expect(screen.getByText("Normal Person")).toBeInTheDocument();

    // Open the filter dropdown and pick "Needs human" (rendered by key,
    // per the identity translator above: t("filterNeedsHuman")).
    fireEvent.click(screen.getByText("filterAll"));
    const option = await screen.findByText("filterNeedsHuman");
    fireEvent.click(option);

    expect(await screen.findByText("Handoff Person")).toBeInTheDocument();
    expect(screen.queryByText("Manual Pause Person")).not.toBeInTheDocument();
    expect(screen.queryByText("Normal Person")).not.toBeInTheDocument();
  });
});

describe("ConversationList — tagCatalogVersion invalidation (P3 adversarial review, item 3)", () => {
  function renderWithVersion(version: number) {
    return render(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[]}
        onConversationsLoaded={() => {}}
        tagCatalogVersion={version}
      />,
    );
  }

  it("a newly-created tag becomes selectable in the filter as soon as tagCatalogVersion bumps — no reload/resync needed", async () => {
    h.tagsCatalog = [{ id: "t1", name: "Favoritos", color: "#f59e0b" }];
    const { rerender } = renderWithVersion(0);
    await waitFor(() => expect(h.tagsFetchCount).toBe(1));

    fireEvent.click(await screen.findByText("tags"));
    expect(await screen.findByText("Favoritos")).toBeInTheDocument();
    expect(screen.queryByText("Cliente frecuente")).not.toBeInTheDocument();

    // Simulate ContactSidebar creating "Cliente frecuente" — the parent
    // (Inbox page) bumps tagCatalogVersion in response to onTagCreated.
    h.tagsCatalog = [
      { id: "t1", name: "Favoritos", color: "#f59e0b" },
      { id: "t2", name: "Cliente frecuente", color: "#8b5cf6" },
    ];
    rerender(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[]}
        onConversationsLoaded={() => {}}
        tagCatalogVersion={1}
      />,
    );

    await waitFor(() => expect(h.tagsFetchCount).toBe(2));
    expect(await screen.findByText("Cliente frecuente")).toBeInTheDocument();
  });

  it("does NOT refetch the tag catalog when only resyncToken bumps (assign/remove of an existing tag must not force a catalog refetch)", async () => {
    h.tagsCatalog = [{ id: "t1", name: "Favoritos", color: "#f59e0b" }];
    const { rerender } = render(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[]}
        onConversationsLoaded={() => {}}
        tagCatalogVersion={0}
        resyncToken={0}
      />,
    );
    await waitFor(() => expect(h.tagsFetchCount).toBe(1));

    rerender(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[]}
        onConversationsLoaded={() => {}}
        tagCatalogVersion={0}
        resyncToken={1}
      />,
    );

    // Give any (incorrect) effect a chance to fire before asserting it didn't.
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(h.tagsFetchCount).toBe(1);
  });

  it("preserves selectedTagIds / OR-filter behavior across a catalog refresh", async () => {
    h.tagsCatalog = [
      { id: "t1", name: "Favoritos", color: "#f59e0b" },
      { id: "t2", name: "Pendiente", color: "#3b82f6" },
    ];
    const contactWithFavoritos = taggedContact("Has Favoritos", [
      { id: "t1", name: "Favoritos", color: "#f59e0b", user_id: "u-1", created_at: "2026-01-01T00:00:00Z" },
    ]);
    const conversation = conv({ id: "conv-fav", contact_id: "ct-fav", contact: contactWithFavoritos });

    const { rerender } = render(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[conversation]}
        onConversationsLoaded={() => {}}
        tagCatalogVersion={0}
      />,
    );
    await screen.findByText("Has Favoritos");

    // The seeded conversation's contact also carries a "Favoritos" badge
    // chip, so the plain text is ambiguous — the dropdown option is the
    // only one with the menuitemcheckbox role.
    await waitFor(() => expect(h.tagsFetchCount).toBe(1));
    fireEvent.click(screen.getByText("tags"));
    const favoritosOption = await screen.findByRole("menuitemcheckbox", { name: "Favoritos" });
    fireEvent.click(favoritosOption);
    // Wait for React to commit selectedTagIds before refreshing the catalog.
    // An un-awaited click can race with the rerender in the mandatory
    // full-suite runner even though the filter itself is correct.
    await waitFor(() => expect(screen.getByRole("menuitemcheckbox", { name: "Favoritos" }))
      .toHaveAttribute("aria-checked", "true"));
    expect(screen.getByText("Has Favoritos")).toBeInTheDocument();

    h.tagsCatalog = [...h.tagsCatalog, { id: "t3", name: "Reclamo", color: "#ec4899" }];
    rerender(
      <ConversationList
        accountId="acct-1"
        activeConversationId={null}
        onSelect={() => {}}
        conversations={[conversation]}
        onConversationsLoaded={() => {}}
        tagCatalogVersion={1}
      />,
    );

    // Wait for the refreshed catalog to finish and confirm the selected tag
    // remains checked, not just that the pre-refresh conversation still exists.
    await waitFor(() => expect(h.tagsFetchCount).toBe(2));
    // Radix may keep the checkbox menu open after selection. Do not click the
    // trigger unconditionally: that would close an already-open menu.
    if (!screen.queryByRole("menuitemcheckbox", { name: "Favoritos" })) {
      fireEvent.click(screen.getByText("tags"));
    }
    await waitFor(() => expect(screen.getByRole("menuitemcheckbox", { name: "Favoritos" }))
      .toHaveAttribute("aria-checked", "true"));
    await waitFor(() => expect(screen.getByRole("menuitemcheckbox", { name: "Reclamo" }))
      .toHaveAttribute("aria-checked", "false"));
    expect(screen.getByText("Has Favoritos")).toBeInTheDocument();
  });
});


describe("ConversationList — commercial payment pending", () => {
  const eligible = conv({
    id: "payment-chat",
    contact_id: "ct-payment-chat",
    contact: contact("Pago Cliente"),
    last_message_text: "Yape enviado",
  });
  const ordinary = conv({
    id: "ordinary-chat",
    contact_id: "ct-ordinary-chat",
    contact: contact("Otro Cliente"),
    last_message_text: "Consulta",
  });

  it.each(["commercial", "supervisor"] as const)(
    "%s sees the row badge (no top filter) only for active payment markers",
    async (role) => {
      h.paymentRows = [
        { conversation_id: "payment-chat", expires_at: new Date(Date.now() + 60_000).toISOString() },
        { conversation_id: "ordinary-chat", expires_at: new Date(Date.now() - 60_000).toISOString() },
      ];
      renderList([eligible, ordinary], role);
      expect(await screen.findByText("Pago Cliente")).toBeTruthy();
      await waitFor(() => expect(screen.getByTitle("Caduca 24 horas después de enviar los métodos de pago")).toBeTruthy());
      expect(h.paymentReads).toBe(1);
      expect(h.eqCalls).toContainEqual(["commercial_payment_pending", "account_id", "acct-1"]);
      // the top yellow filter is gone; only the per-row badge remains, and only for the active marker
      expect(screen.queryByRole("button", { name: "Pago pendiente" })).toBeNull();
      expect(screen.getAllByTitle("Caduca 24 horas después de enviar los métodos de pago")).toHaveLength(1);
      expect(screen.getByText("Otro Cliente")).toBeTruthy();
    },
  );

  it.each([
    ["owner", null], ["admin", null], ["owner", "logistics"], ["admin", "logistics"],
  ] as const)("account %s (operational role %s) sees the row badge through the union of roles", async (accountRole, operationalRole) => {
    h.paymentRows = [{ conversation_id: "payment-chat", expires_at: new Date(Date.now() + 60_000).toISOString() }];
    renderList([eligible], operationalRole, accountRole);
    expect(await screen.findByText("Pago Cliente")).toBeTruthy();
    await waitFor(() => expect(screen.getByTitle("Caduca 24 horas después de enviar los métodos de pago")).toBeTruthy());
    expect(h.paymentReads).toBe(1);
  });

  it.each([["agent", "logistics"], ["agent", null], ["viewer", null]] as const)(
    "account %s with operational role %s never queries or shows the marker",
    async (accountRole, operationalRole) => {
      h.paymentRows = [{ conversation_id: "payment-chat", expires_at: new Date(Date.now() + 60_000).toISOString() }];
      renderList([eligible], operationalRole, accountRole);
      expect(await screen.findByText("Pago Cliente")).toBeTruthy();
      expect(screen.queryByTitle("Caduca 24 horas después de enviar los métodos de pago")).toBeNull();
      expect(h.paymentReads).toBe(0);
    },
  );

  it("logistics and users without a role never query or show commercial markers", async () => {
    h.paymentRows = [{ conversation_id: "payment-chat", expires_at: new Date(Date.now() + 60_000).toISOString() }];
    renderList([eligible], "logistics");
    expect(await screen.findByText("Pago Cliente")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Pago pendiente" })).toBeNull();
    expect(screen.queryByTitle("Caduca 24 horas después de enviar los métodos de pago")).toBeNull();
    expect(h.paymentReads).toBe(0);
  });
});

describe("ConversationList — \"Pago pendiente\" filter", () => {
  const chat = (id: string, name: string, extra: Partial<Conversation> = {}) =>
    conv({ id, contact_id: `ct-${id}`, contact: contact(name), last_message_text: "hola", ...extra });
  const pending = chat("p1", "Pendiente Uno");
  const older = chat("p2", "Pendiente Antiguo"); // beyond the first page: only reachable by id
  const other = chat("o1", "Otro Cliente");
  const marker = (id: string, ms = 3_600_000) => ({ conversation_id: id, expires_at: new Date(Date.now() + ms).toISOString() });

  // Same contract as the Inbox page: whatever the list loads replaces the conversations it renders.
  function Harness({ role = "commercial" as const }: { role?: "commercial" | "supervisor" | "logistics" }) {
    const [rows, setRows] = useState<Conversation[]>([]);
    return (
      <ConversationList accountId="acct-1" operationalRole={role} activeConversationId={null}
        onSelect={() => {}} conversations={rows} onConversationsLoaded={setRows} />
    );
  }
  const choose = async (from: string, to: string) => {
    fireEvent.click(screen.getByRole("button", { name: from }));
    fireEvent.click(await screen.findByRole("menuitem", { name: to }));
  };
  const start = async () => {
    render(<Harness />);
    await screen.findByText("Otro Cliente");
    await waitFor(() => expect(h.paymentReads).toBeGreaterThan(0));
  };

  beforeEach(() => {
    h.normalRows = [pending, other];
    h.byIdRows = [pending, older, other];
    h.paymentRows = [marker("p1"), marker("p2")];
  });
  afterEach(() => vi.useRealTimers());

  it("is the last status option, below Closed", async () => {
    await start();
    fireEvent.click(screen.getByRole("button", { name: "filterAll" }));
    const labels = (await screen.findAllByRole("menuitem")).map((item) => item.textContent);
    expect(labels).toEqual(["filterAll", "filterUnread", "filterNeedsHuman", "filterOpen", "filterPending", "filterClosed", "filterPaymentPending"]);
  });

  it("is not offered to a logistics-only user", async () => {
    render(<Harness role="logistics" />);
    await screen.findByText("Otro Cliente");
    fireEvent.click(screen.getByRole("button", { name: "filterAll" }));
    await screen.findByRole("menuitem", { name: "filterClosed" });
    expect(screen.queryByRole("menuitem", { name: "filterPaymentPending" })).toBeNull();
  });

  it("shows only marked chats, loading them by id within the account, then restores the full list", async () => {
    await start();
    await choose("filterAll", "filterPaymentPending");
    expect(await screen.findByText("Pendiente Antiguo")).toBeTruthy();
    expect(screen.getByText("Pendiente Uno")).toBeTruthy();
    expect(screen.queryByText("Otro Cliente")).toBeNull();
    expect(h.idRequests).toEqual([["p1", "p2"]]);
    expect(h.eqCalls).toContainEqual(["conversations", "account_id", "acct-1"]);
    expect(h.eqCalls).toContainEqual(["conversations", "contact.blocked", false]);

    await choose("filterPaymentPending", "filterAll");
    expect(await screen.findByText("Otro Cliente")).toBeTruthy();
    expect(screen.queryByText("Pendiente Antiguo")).toBeNull();
  });

  it("drops an expired marker on its own, without reloading the list", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    h.paymentRows = [marker("p1", 12_000), marker("p2")];
    await start();
    await choose("filterAll", "filterPaymentPending");
    expect(await screen.findByText("Pendiente Uno")).toBeTruthy();
    await act(() => vi.advanceTimersByTimeAsync(20_000));
    expect(screen.queryByText("Pendiente Uno")).toBeNull();
    expect(screen.getByText("Pendiente Antiguo")).toBeTruthy();
    expect(h.idRequests).toHaveLength(1);
  });

  it("follows the marker poll: a removed marker leaves, a new one is loaded", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    h.paymentRows = [marker("p1")];
    await start();
    await choose("filterAll", "filterPaymentPending");
    expect(await screen.findByText("Pendiente Uno")).toBeTruthy();

    h.paymentRows = [marker("p2")];
    await act(() => vi.advanceTimersByTimeAsync(30_000));
    expect(await screen.findByText("Pendiente Antiguo")).toBeTruthy();
    expect(screen.queryByText("Pendiente Uno")).toBeNull();
    expect(h.idRequests).toEqual([["p1"], ["p2"]]);

    // An unchanged poll costs no further conversation reads.
    await act(() => vi.advanceTimersByTimeAsync(60_000));
    expect(h.idRequests).toHaveLength(2);
  });

  it("combines with the search and asks nothing by id while searching", async () => {
    h.contactSearchRows = [older, other];
    await start();
    await choose("filterAll", "filterPaymentPending");
    await screen.findByText("Pendiente Antiguo");
    h.idRequests.length = 0;
    fireEvent.change(screen.getByRole("textbox", { name: "Buscar conversaciones" }), { target: { value: "cliente antiguo" } });
    h.contactSearchRows = [chat("p2", "Cliente Antiguo"), chat("o2", "Cliente Antiguo Sin Pago")];
    expect(await screen.findByText("Cliente Antiguo")).toBeTruthy();
    expect(screen.queryByText("Cliente Antiguo Sin Pago")).toBeNull();
    expect(h.idRequests).toEqual([]);
  });

  it("splits a large set into requests of at most 100 ids", async () => {
    h.paymentRows = Array.from({ length: 250 }, (_, i) => marker(`m${i}`));
    h.byIdRows = [chat("m249", "Marcado Final")];
    await start();
    await choose("filterAll", "filterPaymentPending");
    expect(await screen.findByText("Marcado Final")).toBeTruthy();
    expect(h.idRequests.map((ids) => ids.length)).toEqual([100, 100, 50]);
  });

  it("shows an empty list, not every chat, when nothing is pending", async () => {
    h.paymentRows = [];
    await start();
    await choose("filterAll", "filterPaymentPending");
    expect(await screen.findByText("noConversations")).toBeTruthy();
    expect(h.idRequests).toEqual([]);
  });

  it("reports unreadable markers with a retry instead of an empty result", async () => {
    h.paymentError = true;
    await start();
    await choose("filterAll", "filterPaymentPending");
    expect(await screen.findByRole("alert")).toBeTruthy();
    h.paymentError = false;
    fireEvent.click(screen.getByRole("button", { name: "retry" }));
    expect(await screen.findByText("Pendiente Antiguo")).toBeTruthy();
    expect(screen.queryByRole("alert")).toBeNull();
  });
});
