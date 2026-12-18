// @vitest-environment jsdom
import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { render, screen, cleanup, fireEvent, waitFor, act } from "@testing-library/react";
import { useEffect, useState } from "react";

import { ConversationList } from "./conversation-list";
import { LOGISTICS_CHANGED_EVENT } from "@/components/orders/logistics/api";
import { PAYMENTS_CHANGED_EVENT } from "@/components/orders/payments/api";
import { SHIPMENT_CHANGED_EVENT } from "@/components/orders/shalom/api";
import type { Conversation } from "@/types";

// Estado + Cobranza filters and chips of the Inbox. The conversation SET of a filter comes from the database read model
// (inbox_conversations_by_order_state); chips come from ONE batched call (inbox_conversation_order_states).

vi.mock("next-intl", () => ({
  useTranslations: () => (key: string) => key,
  useLocale: () => "en",
}));

type ChipRow = { conversation_id: string; ui_status: string; financial_status: string | null };
const h = vi.hoisted(() => ({
  access: true,
  baseRows: [] as unknown[],
  filteredRows: [] as unknown[],
  chipRows: [] as ChipRow[],
  chipError: false,
  chipGate: null as Promise<void> | null,
  chipSignals: [] as AbortSignal[],
  filterError: null as Record<string, unknown> | null,
  filterCalls: [] as Array<Record<string, unknown>>,
  chipCalls: [] as Array<Record<string, unknown>>,
  accessCalls: 0,
  plainConversationLoads: 0,
  sources: [] as Array<"rpc" | "table">,
  orFilters: [] as Array<{ source: "rpc" | "table"; filter: string }>,
}));

vi.mock("@/lib/supabase/client", () => ({
  createClient: () => {
    const builderFor = (source: "rpc" | "table", rows: () => unknown[]) => {
      const b: Record<string, unknown> = {
        select: () => b,
        in: () => b,
        not: () => b,
        eq: () => b,
        order: () => b,
        abortSignal: () => b,
        or: (filter: string) => (h.orFilters.push({ source, filter }), b),
        ilike: () => b,
        range: (from: number, to: number) => Promise.resolve(source === "rpc" && h.filterError
          ? { data: null, error: h.filterError }
          : { data: rows().slice(from, to + 1), error: null }),
        then: (resolve: (r: unknown) => unknown) => Promise.resolve({ data: rows(), error: null }).then(resolve),
      };
      return b;
    };
    return {
      rpc: (name: string, args: Record<string, unknown>) => {
        if (name === "order_logistics_access") {
          h.accessCalls++;
          return { abortSignal: () => Promise.resolve({ data: h.access, error: null }) };
        }
        if (name === "inbox_conversation_order_states") {
          h.chipCalls.push(args);
          const result = h.chipError ? { data: null, error: { message: "chips boom" } } : { data: h.chipRows, error: null };
          return { abortSignal: (signal: AbortSignal) => (h.chipSignals.push(signal), (h.chipGate ?? Promise.resolve()).then(() => result)) };
        }
        if (name === "inbox_conversations_by_order_state") {
          h.filterCalls.push(args);
          h.sources.push("rpc");
          return builderFor("rpc", () => h.filteredRows);
        }
        return { abortSignal: () => Promise.resolve({ data: null, error: { code: "PGRST202", message: "function does not exist" } }) };
      },
      from: (table: string) => {
        if (table === "conversations") {
          h.plainConversationLoads++;
          h.sources.push("table");
        }
        return builderFor("table", () => (table === "conversations" ? h.baseRows : []));
      },
    };
  },
}));

const mk = (id: string, name: string, extra: Partial<Conversation> = {}): Conversation =>
  ({
    id, user_id: "u", contact_id: `ct-${id}`, status: "open", unread_count: 0,
    last_message_at: "2026-01-01T00:00:00Z", last_message_text: `msg-${id}`,
    created_at: "2026-01-01T00:00:00Z", updated_at: "2026-01-01T00:00:00Z",
    contact: { id: `ct-${id}`, account_id: "acct-1", name, phone: null, tags: [], created_at: "", updated_at: "" },
    ...extra,
  }) as unknown as Conversation;

let updateList: (next: (list: Conversation[]) => Conversation[]) => void;

function Harness({ resyncToken = 0 }: { resyncToken?: number }) {
  const [list, setList] = useState<Conversation[]>([]);
  useEffect(() => { updateList = setList; }, []);
  return (
    <ConversationList accountId="acct-1" resyncToken={resyncToken} activeConversationId={null} onSelect={() => {}} conversations={list} onConversationsLoaded={setList} />
  );
}

const settle = () => act(async () => { await new Promise((r) => setTimeout(r, 450)); });

beforeEach(() => {
  h.access = true;
  h.baseRows = [mk("1", "Ana"), mk("2", "Beto"), mk("3", "Carla")];
  h.filteredRows = [];
  h.chipRows = [
    { conversation_id: "1", ui_status: "at_destination", financial_status: "partially_paid" },
    { conversation_id: "2", ui_status: "confirmed", financial_status: "unpaid" },
  ];
  h.chipError = false;
  h.chipGate = null; h.chipSignals = []; h.filterError = null;
  h.filterCalls = []; h.chipCalls = []; h.accessCalls = 0; h.plainConversationLoads = 0; h.sources = []; h.orFilters = [];
});
afterEach(cleanup);

describe("Inbox Estado + Cobranza: access", () => {
  it("a user outside the logistics stage sees no filters, no chips and never asks for chips", async () => {
    h.access = false;
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await settle();
    expect(screen.queryByText("orderState")).toBeNull();
    expect(screen.queryByText("orderFinancial")).toBeNull();
    expect(screen.queryByText("orderStates.at_destination")).toBeNull();
    expect(h.chipCalls).toHaveLength(0);
    expect(h.filterCalls).toHaveLength(0);
  });

  it("the access decision comes from the database, once", async () => {
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("orderState")).toBeTruthy());
    expect(h.accessCalls).toBe(1);
    expect(screen.getByText("orderFinancial")).toBeTruthy();
  });
});

describe("Inbox chips", () => {
  it("shows Estado + Cobranza under the chat with a confirmed order, none for chats without one", async () => {
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("orderStates.at_destination")).toBeTruthy());
    expect(screen.getByText("orderFinancials.partially_paid")).toBeTruthy();
    expect(screen.getByText("orderStates.confirmed")).toBeTruthy();
    expect(screen.getByText("orderFinancials.unpaid")).toBeTruthy();
    // Carla has no order: exactly two Estado chips on screen
    expect(screen.getAllByText(/^orderStates\./)).toHaveLength(2);
  });

  it("one batched request for the whole list, never one per conversation", async () => {
    h.baseRows = Array.from({ length: 40 }, (_, i) => mk(String(i + 1), `Chat ${i + 1}`));
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("orderStates.at_destination")).toBeTruthy());
    expect(h.chipCalls).toHaveLength(1);
    expect((h.chipCalls[0].p_conversation_ids as string[]).length).toBe(40);
    expect(h.chipCalls[0].p_account_id).toBe("acct-1");
  });

  it("a chat with an order but no financial row shows only the Estado chip (no invented balance)", async () => {
    h.chipRows = [{ conversation_id: "1", ui_status: "processed", financial_status: null }];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("orderStates.processed")).toBeTruthy());
    expect(screen.queryByText(/^orderFinancials\./)).toBeNull();
  });

  it("retains chips on same-account resync and on chip lookup failure, then replaces them on success", async () => {
    const { rerender } = render(<Harness />);
    await screen.findByText("orderStates.at_destination");
    h.chipError = true;
    rerender(<Harness resyncToken={1} />);
    await settle();
    expect(screen.getByText("orderStates.at_destination")).toBeTruthy();
    h.chipError = false;
    h.chipRows = [{ conversation_id: "1", ui_status: "processed", financial_status: null }];
    rerender(<Harness resyncToken={2} />);
    await screen.findByText("orderStates.processed");
    expect(screen.queryByText("orderStates.at_destination")).toBeNull();
  });

  it("list changes while a chip read is in flight neither cancel nor repeat it; new chats are read afterwards", async () => {
    let release = () => {};
    h.chipGate = new Promise<void>((resolve) => { release = resolve; });
    render(<Harness />);
    await waitFor(() => expect(h.chipCalls).toHaveLength(1));
    act(() => updateList((list) => [...list, mk("4", "Dani")]));
    await settle();
    act(() => updateList((list) => list.map((c) => (c.id === "1" ? { ...c, unread_count: 3 } : c))));
    await settle();
    expect(h.chipCalls).toHaveLength(1);
    expect(h.chipSignals[0].aborted).toBe(false);
    await act(async () => { release(); });
    await waitFor(() => expect(h.chipCalls).toHaveLength(2));
    expect(h.chipCalls[1].p_conversation_ids).toEqual(["4"]);
    expect(screen.getByText("orderStates.at_destination")).toBeTruthy();
  });

  it("a state change supersedes the chip read in flight", async () => {
    h.chipGate = new Promise<void>(() => {});
    render(<Harness />);
    await waitFor(() => expect(h.chipCalls).toHaveLength(1));
    act(() => { window.dispatchEvent(new CustomEvent(LOGISTICS_CHANGED_EVENT)); });
    await waitFor(() => expect(h.chipCalls).toHaveLength(2));
    expect(h.chipSignals[0].aborted).toBe(true);
  });

  it("a failing chip lookup never breaks the list", async () => {
    h.chipError = true;
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await settle();
    expect(screen.queryByRole("alert")).toBeNull();
    expect(screen.queryByText(/^orderStates\./)).toBeNull();
  });
});

describe("Inbox filters (server-side set)", () => {
  async function choose(trigger: string, option: string) {
    fireEvent.click(await screen.findByText(trigger));
    fireEvent.click(await screen.findByText(option));
  }

  it("without filters the list is the normal conversations query", async () => {
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    expect(h.filterCalls).toHaveLength(0);
    await waitFor(() => expect(screen.getByText("orderState")).toBeTruthy());
    await settle();
    expect(h.plainConversationLoads).toBe(1); // access resolving must not refetch the broad Inbox
  });

  it("Estado asks the database for the matching conversations (not a filter over the loaded ones)", async () => {
    h.filteredRows = [mk("9", "Fuera de la primera pagina")];
    h.chipRows = [{ conversation_id: "9", ui_status: "at_destination", financial_status: null }];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await choose("orderState", "orderStates.at_destination");
    await waitFor(() => expect(screen.getByText("Fuera de la primera pagina")).toBeTruthy());
    expect(h.filterCalls.at(-1)).toEqual({ p_account_id: "acct-1", p_status: "at_destination", p_financial: null });
    expect(screen.queryByText("Ana")).toBeNull();
  });

  it("Cobranza alone", async () => {
    h.filteredRows = [mk("2", "Beto")];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await choose("orderFinancial", "orderFinancials.balance");
    await waitFor(() => expect(h.filterCalls.length).toBeGreaterThan(0));
    expect(h.filterCalls.at(-1)).toEqual({ p_account_id: "acct-1", p_status: null, p_financial: "balance" });
  });

  it("Estado + Cobranza are sent together", async () => {
    h.filteredRows = [mk("1", "Ana")];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await choose("orderState", "orderStates.at_destination");
    await choose("orderFinancial", "orderFinancials.partially_paid");
    await waitFor(() => expect(h.filterCalls.some((c) => c.p_status === "at_destination" && c.p_financial === "partially_paid")).toBe(true));
  });

  it("Estado combines with the search: the search branches run on top of the filtered set", async () => {
    h.filteredRows = [mk("1", "Ana")];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await choose("orderState", "orderStates.at_destination");
    await waitFor(() => expect(h.filterCalls.length).toBeGreaterThan(0));
    h.orFilters = [];
    fireEvent.change(screen.getByPlaceholderText("searchPlaceholder"), { target: { value: "ana" } });
    await settle();
    expect(h.orFilters.length).toBeGreaterThan(0);
    expect(h.orFilters.every((f) => f.source === "rpc")).toBe(true);
    expect(h.filterCalls.at(-1)?.p_status).toBe("at_destination");
  });


  it("a server-confirmed match survives a stale cached chip and refreshes after loading", async () => {
    h.filteredRows = [mk("1", "Ana")];
    h.chipRows = [{ conversation_id: "1", ui_status: "in_transit", financial_status: "unpaid" }];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("orderStates.in_transit")).toBeTruthy());
    const before = h.chipCalls.length;
    h.chipRows = [{ conversation_id: "1", ui_status: "finalized", financial_status: "paid" }];
    await choose("orderState", "orderStates.finalized");
    await waitFor(() => expect(h.filterCalls.some((c) => c.p_status === "finalized")).toBe(true));
    expect(screen.getByText("Ana")).toBeTruthy();
    await waitFor(() => expect(screen.getByTitle("orderState").textContent).toBe("orderStates.finalized"));
    expect(h.chipCalls.length).toBeGreaterThan(before);
  });

  it("a paid server match survives an unpaid cached chip", async () => {
    h.filteredRows = [mk("2", "Beto")];
    h.chipRows = [{ conversation_id: "2", ui_status: "confirmed", financial_status: "unpaid" }];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("orderFinancials.unpaid")).toBeTruthy());
    h.chipRows = [{ conversation_id: "2", ui_status: "confirmed", financial_status: "paid" }];
    await choose("orderFinancial", "orderFinancials.paid");
    await waitFor(() => expect(h.filterCalls.some((c) => c.p_financial === "paid")).toBe(true));
    // The RPC invocation precedes the async row fetch + React render.
    // Wait for the server-confirmed conversation to appear rather than
    // asserting synchronously while the prior empty state is still shown.
    await waitFor(() => expect(screen.getByText("Beto")).toBeTruthy());
    await waitFor(() => expect(screen.getByTitle("orderFinancial").textContent).toBe("orderFinancials.paid"));
  });

  it("clearing both order filters restores the normal conversation query", async () => {
    h.filteredRows = [mk("1", "Ana")];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("orderState")).toBeTruthy());
    await choose("orderState", "orderStates.at_destination");
    await choose("orderFinancial", "orderFinancials.partially_paid");
    await waitFor(() => expect(h.filterCalls.some((c) => c.p_status === "at_destination" && c.p_financial === "partially_paid")).toBe(true));
    const before = h.plainConversationLoads;
    fireEvent.click(screen.getByLabelText("orderState"));
    fireEvent.click(await screen.findByText("orderStateAll"));
    fireEvent.click(screen.getByLabelText("orderFinancial"));
    fireEvent.click(await screen.findByText("orderFinancialAll"));
    await waitFor(() => expect(h.plainConversationLoads).toBe(before + 1));
    expect(screen.getByText("Carla")).toBeTruthy();
  });

  it("Cobranza combines with Unread (client side, over the server set)", async () => {
    h.filteredRows = [mk("1", "Ana", { unread_count: 2 }), mk("2", "Beto", { unread_count: 0 })];
    h.chipRows = [
      { conversation_id: "1", ui_status: "confirmed", financial_status: "unpaid" },
      { conversation_id: "2", ui_status: "confirmed", financial_status: "unpaid" },
    ];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await choose("orderFinancial", "orderFinancials.unpaid");
    await waitFor(() => expect(screen.getByText("Beto")).toBeTruthy());
    fireEvent.click(screen.getByText("filterAll"));
    fireEvent.click(await screen.findByText("filterUnread"));
    await waitFor(() => expect(screen.queryByText("Beto")).toBeNull());
    expect(screen.getByText("Ana")).toBeTruthy();
  });

  it("Estado combines with the open / closed status filter", async () => {
    h.filteredRows = [mk("1", "Ana", { status: "open" }), mk("2", "Beto", { status: "closed" })];
    h.chipRows = [
      { conversation_id: "1", ui_status: "in_transit", financial_status: null },
      { conversation_id: "2", ui_status: "in_transit", financial_status: null },
    ];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await choose("orderState", "orderStates.in_transit");
    await waitFor(() => expect(screen.getByText("Beto")).toBeTruthy());
    fireEvent.click(screen.getByText("filterAll"));
    fireEvent.click(await screen.findByText("filterClosed"));
    await waitFor(() => expect(screen.queryByText("Ana")).toBeNull());
    expect(screen.getByText("Beto")).toBeTruthy();
  });

  it("a failed filtered load logs the database error code", async () => {
    const log = vi.spyOn(console, "error").mockImplementation(() => {});
    h.filterError = { message: "canceling statement due to statement timeout", code: "57014", details: null, hint: null };
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await choose("orderState", "orderStates.at_destination");
    await waitFor(() => expect(log).toHaveBeenCalledWith("Failed to fetch conversations:", expect.objectContaining({ code: "57014" })));
    log.mockRestore();
  });

  it("a filter with no matches shows the empty state, not an error", async () => {
    h.filteredRows = [];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    await choose("orderState", "orderStates.finalized");
    await waitFor(() => expect(screen.getByText("noConversations")).toBeTruthy());
    expect(screen.queryByRole("alert")).toBeNull();
  });
});

describe("Inbox refresh events (no polling)", () => {
  it.each([LOGISTICS_CHANGED_EVENT, SHIPMENT_CHANGED_EVENT, PAYMENTS_CHANGED_EVENT])("%s re-reads the chips in one batch", async (eventName) => {
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("orderStates.at_destination")).toBeTruthy());
    const before = h.chipCalls.length;
    h.chipRows = [{ conversation_id: "1", ui_status: "finalized", financial_status: "paid" }];
    act(() => { window.dispatchEvent(new CustomEvent(eventName)); });
    await waitFor(() => expect(screen.getByText("orderStates.finalized")).toBeTruthy());
    expect(h.chipCalls.length).toBe(before + 1);
    expect(h.filterCalls).toHaveLength(0); // no filter active: the list itself is not reloaded
  });

  it("with a filter active the list is reloaded too", async () => {
    h.filteredRows = [mk("1", "Ana")];
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
    fireEvent.click(await screen.findByText("orderState"));
    fireEvent.click(await screen.findByText("orderStates.at_destination"));
    await waitFor(() => expect(h.filterCalls.length).toBeGreaterThan(0));
    const before = h.filterCalls.length;
    act(() => { window.dispatchEvent(new CustomEvent(LOGISTICS_CHANGED_EVENT)); });
    await waitFor(() => expect(h.filterCalls.length).toBeGreaterThan(before));
  });
});
