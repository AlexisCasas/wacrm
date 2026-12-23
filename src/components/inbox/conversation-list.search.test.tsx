// @vitest-environment jsdom
import { useState } from "react";
import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { render, screen, cleanup, fireEvent, waitFor, act } from "@testing-library/react";
import { ConversationList } from "./conversation-list";
import type { Conversation } from "@/types";

vi.mock("next-intl", () => ({
  useTranslations: () => (key: string) => key,
  useLocale: () => "en",
}));

const h = vi.hoisted(() => ({
  // rows each "branch" returns, keyed by source; error switch for failures
  rows: { contact: [] as unknown[], message: [] as unknown[], normal: [] as unknown[], order: [] as unknown[] },
  orders: [] as { contact_id: string | null }[],
  failOrders: false,
  orderPhones: [] as string[][],
  orderContactIds: [] as string[][],
  orderQueries: 0,
  rpcWindows: [] as Array<{ p_account: string; p_phones: string[]; p_after: string | null; p_before: string | null; p_limit: number }>,
  rpcRows: [] as Array<Array<{ contact_id: string | null }>>,
  contactRpcRows: [] as Array<{ contact_id: string | null }>,
  contactRpcCalls: [] as Array<{ p_account: string; p_phones: string[]; p_limit: number }>,
  fail: false,
  failBroad: false,
  deferRanges: false,
  pending: [] as Array<{ source: string; from: number; signal: AbortSignal | undefined; resolve: (r: { data: unknown[] | null; error: { message: string } | null }) => void }>,
  orFilters: [] as string[],
  ilikePatterns: [] as string[],
  ranges: [] as { source: string; from: number; to: number }[],
  eqCalls: [] as [string, string, unknown][],
}));

vi.mock("@/lib/supabase/client", () => ({
  createClient: () => ({
    rpc: (name: string, args: { p_account: string; p_phones: string[]; p_after?: string | null; p_before?: string | null; p_limit: number }) => {
      // Assignee roster: empty here, so no assignee filter or labels.
      if (name === "inbox_assignees") return Promise.resolve({ data: [], error: null });
      // Logistics access probe of the Estado / Cobranza filters: this user does not work the logistics stage, so no filters and no chips.
      if (name === "order_logistics_access") return { abortSignal: () => Promise.resolve({ data: false, error: null }) };
      if (name === "search_contact_ids_by_phone") {
        h.contactRpcCalls.push({ p_account: args.p_account, p_phones: args.p_phones, p_limit: args.p_limit });
        return { abortSignal: () => Promise.resolve({ data: h.contactRpcRows, error: null }) };
      }
      h.orderQueries++;
      h.orderPhones.push(args.p_phones);
      const window = {
        p_account: args.p_account,
        p_phones: args.p_phones,
        p_after: args.p_after ?? null,
        p_before: args.p_before ?? null,
        p_limit: args.p_limit,
      };
      h.rpcWindows.push(window);
      const index = h.rpcWindows.length - 1;
      const result = { data: h.rpcRows[index] ?? [], error: h.failOrders ? { message: "orders boom" } : null };
      return { abortSignal: () => Promise.resolve(result) };
    },
    from: (table: string) => {
      let source: "normal" | "contact" | "message" | "order" = "normal";
      let signal: AbortSignal | undefined;
      const b: Record<string, unknown> = {
        select: () => b,
        in: (col: string, vals: string[]) => {
          if (table === "order_confirmations") { h.orderQueries++; h.orderPhones.push(vals); }
          else if (col === "contact_id") { source = "order"; h.orderContactIds.push(vals); }
          return b;
        },
        not: () => b,
        eq: (c: string, v: unknown) => (h.eqCalls.push([table, c, v]), b),
        order: () => b,
        abortSignal: (value: AbortSignal) => { signal = value; return b; },
        or: (f: string) => ((source = "contact"), h.orFilters.push(f), b),
        ilike: (_c: string, p: string) => ((source = "message"), h.ilikePatterns.push(p), b),
        range: (from: number, to: number) => {
          if (table === "order_confirmations") {
            if (h.failOrders) return Promise.resolve({ data: null, error: { message: "orders boom" } });
            return Promise.resolve({ data: h.orders.slice(from, to + 1), error: null });
          }
          h.ranges.push({ source, from, to });
          if (h.deferRanges) return new Promise<{ data: unknown[] | null; error: { message: string } | null }>((resolve) => h.pending.push({ source, from, signal, resolve }));
          if (h.fail || (h.failBroad && source !== "order")) return Promise.resolve({ data: null, error: { message: "boom" } });
          return Promise.resolve({ data: h.rows[source].slice(from, to + 1), error: null });
        },
        then: (resolve: (r: unknown) => unknown) =>
          Promise.resolve({ data: table === "tags" ? [] : h.rows.normal, error: h.fail && table !== "tags" ? { message: "boom" } : null }).then(resolve),
      };
      return b;
    },
  }),
}));

const mk = (id: string, name: string, phone: string | null): Conversation =>
  ({
    id, user_id: "u", contact_id: `ct-${id}`, status: "open", unread_count: 0,
    last_message_at: "2026-01-01T00:00:00Z", last_message_text: "hola",
    created_at: "2026-01-01T00:00:00Z", updated_at: "2026-01-01T00:00:00Z",
    contact: { id: `ct-${id}`, account_id: "acct-1", name, phone, tags: [], created_at: "", updated_at: "" },
  }) as unknown as Conversation;

function Harness({ initial, resyncToken = 0 }: { initial?: Conversation[]; resyncToken?: number }) {
  const [list, setList] = useState<Conversation[]>(initial ?? []);
  return (
    <ConversationList
      accountId="acct-1"
      resyncToken={resyncToken}
      activeConversationId={null}
      onSelect={() => {}}
      conversations={list}
      onConversationsLoaded={setList}
    />
  );
}

async function type(value: string) {
  fireEvent.change(screen.getByPlaceholderText("searchPlaceholder"), { target: { value } });
  await act(async () => { await new Promise((r) => setTimeout(r, 450)); });
}

beforeEach(() => {
  h.rows = { contact: [], message: [], normal: [], order: [] };
  h.orders = []; h.failOrders = false; h.orderPhones = []; h.orderContactIds = []; h.orderQueries = 0; h.rpcWindows = []; h.rpcRows = []; h.contactRpcRows = []; h.contactRpcCalls = [];
  h.fail = false; h.failBroad = false; h.orFilters = []; h.ilikePatterns = []; h.ranges = []; h.eqCalls = [];
  h.deferRanges = false; h.pending = [];
});
afterEach(cleanup);

describe("Inbox search (FIX-01)", () => {
  it.each(["987654321", "+51 987 654 321", "987-654-321", "(51) 987-654-321"])(
    "phone typed as %s finds the contact (exact normalized filter)",
    async (typed) => {
      h.contactRpcRows = [{ contact_id: "ct-1" }];
      h.rows.order = [mk("1", "Ana", "51987654321")];
      render(<Harness />);
      await waitFor(() => expect(screen.queryByRole("alert")).toBeNull());
      await type(typed);
      await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
      expect(h.contactRpcCalls.at(-1)?.p_phones).toEqual(["51987654321", "987654321"]);
      expect(h.orderQueries).toBe(0);
    },
  );

  it("name with accents and special characters is quoted and still found", async () => {
    h.rows.contact = [mk("1", "José, Ñandú (VIP)", "51900000001")];
    render(<Harness />);
    await type("José, Ñandú (VIP)");
    await waitFor(() => expect(screen.getByText("José, Ñandú (VIP)")).toBeTruthy());
    expect(h.orFilters.at(-1)).toContain('name.ilike."%José, Ñandú (VIP)%"');
    expect(h.ilikePatterns.at(-1)).toBe("%José, Ñandú (VIP)%");
  });

  it("LIKE wildcards in the term are escaped for the message branch", async () => {
    render(<Harness />);
    await type("50%_off");
    await waitFor(() => expect(h.ilikePatterns.length).toBeGreaterThan(0));
    expect(h.ilikePatterns.at(-1)).toBe("%50\\%\\_off%");
  });

  it("no match shows the empty message, not an error", async () => {
    render(<Harness />);
    await type("zzzz");
    await waitFor(() => expect(screen.getByText("noConversations")).toBeTruthy());
    expect(screen.queryByRole("alert")).toBeNull();
  });

  it("query failure shows an alert with retry, and retry recovers", async () => {
    render(<Harness />);
    await waitFor(() => expect(screen.queryByRole("alert")).toBeNull());
    h.fail = true;
    await type("maria");
    await waitFor(() => expect(screen.getByRole("alert")).toBeTruthy());
    expect(screen.getByText("loadError")).toBeTruthy();
    expect(screen.queryByText("noConversations")).toBeNull();

    h.fail = false;
    h.rows.contact = [mk("1", "Maria", "51911111111")];
    fireEvent.click(screen.getByText("retry"));
    await waitFor(() => expect(screen.getByText("Maria")).toBeTruthy());
    expect(screen.queryByRole("alert")).toBeNull();
  });

  it("keeps the last same-query rows visible with a retry after a timeout, never a different query", async () => {
    h.rows.normal = [mk("1", "Ana", "51911111111")];
    const { rerender } = render(<Harness />);
    await screen.findByText("Ana");
    h.fail = true;
    rerender(<Harness resyncToken={1} />);
    await screen.findByText("staleResults");
    expect(screen.getByText("Ana")).toBeTruthy();
    h.fail = false;
    fireEvent.click(screen.getByText("retry"));
    await waitFor(() => expect(screen.queryByRole("alert")).toBeNull());
    expect(screen.getByText("Ana")).toBeTruthy();
    h.fail = true;
    await type("Ana");
    await screen.findByText("loadError");
    expect(screen.queryByText("staleResults")).toBeNull();
    expect(screen.queryByText("Ana")).toBeNull();
  });

  it("scopes Inbox conversation queries to the authenticated account while preserving blocked filtering", async () => {
    render(<Harness />);
    await type("ana");
    await waitFor(() => expect(h.ranges.length).toBeGreaterThan(0));
    expect(h.eqCalls).toContainEqual(["conversations", "account_id", "acct-1"]);
    expect(h.eqCalls).toContainEqual(["conversations", "contact.blocked", false]);
    expect(h.eqCalls.filter(([, col]) => col === "contact.account_id")).toEqual([["conversations", "contact.account_id", "acct-1"]]);
  });

  it("keeps one- and two-character search semantics without the new predicate", async () => {
    render(<Harness />);
    await type("a");
    await waitFor(() => expect(h.ranges.some(r => r.source === "contact")).toBe(true));
    await type("an");
    await waitFor(() => expect(h.orFilters.length).toBeGreaterThan(1));
    expect(h.eqCalls.some(([, col]) => col === "contact.account_id")).toBe(false);
  });

  it("uses the account supplied to the component for a second tenant", async () => {
    function AccountBHarness() {
      const [list, setList] = useState<Conversation[]>([]);
      return (
        <ConversationList
          accountId="acct-b"
          activeConversationId={null}
          onSelect={() => {}}
          conversations={list}
          onConversationsLoaded={setList}
        />
      );
    }
    render(<AccountBHarness />);
    await type("ana");
    await waitFor(() =>
      expect(h.eqCalls).toContainEqual(["conversations", "account_id", "acct-b"]),
    );
    expect(h.eqCalls.filter(([, col]) => col === "contact.account_id")).toEqual([["conversations", "contact.account_id", "acct-b"]]);
  });

  it("does not query conversations or tags before accountId is resolved", async () => {
    const [list] = [([] as Conversation[])];
    render(
      <ConversationList
        accountId={null}
        activeConversationId={null}
        onSelect={() => {}}
        conversations={list}
        onConversationsLoaded={() => {}}
      />,
    );
    await act(async () => { await new Promise((r) => setTimeout(r, 20)); });
    expect(h.eqCalls).toEqual([]);
    expect(h.orderQueries).toBe(0);
  });

  it("scopes the order lookup to the current account", async () => {
    h.rpcRows = [[{ contact_id: "ct-b1" }]];
    h.rows.order = [mk("b1", "Order Match", "")];
    render(<Harness />);
    await type("987654321");
    await waitFor(() => expect(h.orderQueries).toBe(1));
    expect(h.rpcWindows[0]?.p_account).toBe("acct-1");
  });

  it("pages each branch past 1000 rows", async () => {
    h.rows.contact = Array.from({ length: 2300 }, (_, i) => mk(`c${i}`, `Ana ${i}`, `5190000${String(i).padStart(4, "0")}`));
    render(<Harness />);
    await type("ana");
    await waitFor(() => expect(h.ranges.filter((r) => r.source === "contact").length).toBe(3));
    expect(h.ranges.filter((r) => r.source === "contact").map((r) => r.from)).toEqual([0, 1000, 2000]);
  });

  it("status filters still apply to search results", async () => {
    const closed = { ...mk("2", "Ana Cerrada", "51922222222"), status: "closed" } as Conversation;
    h.rows.contact = [mk("1", "Ana Abierta", "51911111111"), closed];
    render(<Harness />);
    await type("ana");
    await waitFor(() => expect(screen.getByText("Ana Cerrada")).toBeTruthy());
    fireEvent.click(screen.getByText("filterAll"));
    fireEvent.click(await screen.findByText("filterClosed"));
    await waitFor(() => expect(screen.queryByText("Ana Abierta")).toBeNull());
    expect(screen.getByText("Ana Cerrada")).toBeTruthy();
  });

  describe("FIX 02: phone on the order", () => {
    const bsuidOnly = (id: string, name: string) => ({ ...mk(id, name, ""), contact: { ...mk(id, name, "").contact, phone: "" } }) as Conversation;

    it("a complete phone also consults orders and shows the BSUID-only conversation with the badge", async () => {
      h.rpcRows = [[{ contact_id: "ct-b1" }, { contact_id: "ct-b1" }]]; // two orders, one contact
      h.rows.order = [bsuidOnly("b1", "Solo Bsuid")];
      render(<Harness />);
      await type("+51 954 953 878");
      await waitFor(() => expect(screen.getByText("Solo Bsuid")).toBeTruthy());
      expect(h.orderPhones.at(-1)).toEqual(["51954953878", "954953878"]);
      expect(h.orderContactIds.at(-1)).toEqual(["ct-b1"]);
      expect(screen.getByText("matchedByOrder")).toBeTruthy();
    });

    it("a conversation already found through the contact is not duplicated nor badged", async () => {
      h.contactRpcRows = [{ contact_id: "ct-1" }];
      h.rows.order = [mk("1", "Ana", "51987654321")];
      h.orders = [{ contact_id: "ct-1" }];
      h.rows.order = [mk("1", "Ana", "51987654321")];
      render(<Harness />);
      await type("987654321");
      await waitFor(() => expect(screen.getByText("Ana")).toBeTruthy());
      expect(screen.getAllByText("Ana")).toHaveLength(1);
      expect(screen.queryByText("matchedByOrder")).toBeNull();
    });

    it("text, names and phone fragments never query orders", async () => {
      render(<Harness />);
      await type("maria");
      await waitFor(() => expect(h.ranges.length).toBeGreaterThan(0));
      await type("654 321");
      await type("1234");
      expect(h.orderQueries).toBe(0);
    });

    it("one phone on orders of several contacts shows every match and selects none", async () => {
      const onSelect = vi.fn();
      h.rpcRows = [[{ contact_id: "ct-b1" }, { contact_id: "ct-b2" }, { contact_id: "ct-b3" }]];
      h.rows.order = [bsuidOnly("b1", "Uno"), bsuidOnly("b2", "Dos"), bsuidOnly("b3", "Tres")];
      function Wrap() {
        const [list, setList] = useState<Conversation[]>([]);
        return <ConversationList accountId="acct-1" activeConversationId={null} onSelect={onSelect} conversations={list} onConversationsLoaded={setList} />;
      }
      render(<Wrap />);
      await type("987654321");
      await waitFor(() => expect(screen.getAllByText("matchedByOrder")).toHaveLength(3));
      expect(onSelect).not.toHaveBeenCalled();
    });

    it("orders with a deleted contact (null) are ignored", async () => {
      h.rpcRows = [[{ contact_id: null }]];
      render(<Harness />);
      await type("987654321");
      await waitFor(() => expect(h.orderQueries).toBe(6));
      expect(h.orderContactIds).toEqual([]);
      await waitFor(() => expect(screen.getByText("noConversations")).toBeTruthy());
    });

    it("more than 100 matching contacts: expands 100 and says there are more", async () => {
      h.rpcRows = [Array.from({ length: 101 }, (_, i) => ({ contact_id: `ct-x${i}` }))];
      h.rows.order = Array.from({ length: 100 }, (_, i) => bsuidOnly(`x${i}`, `Cliente ${i}`));
      render(<Harness />);
      await type("987654321");
      await waitFor(() => expect(screen.getByRole("status")).toBeTruthy());
      expect(screen.getByText("orderMatchesTruncated")).toBeTruthy();
      expect(h.orderContactIds.at(-1)).toHaveLength(100);
    });

    it("finds a contact through the indexed normalized phone RPC", async () => {
      h.contactRpcRows = [{ contact_id: "ct-b1" }];
      h.rows.order = [mk("b1", "Formato Histórico", "51942309277")];
      render(<Harness />);
      await type("+51 942-309-277");
      await waitFor(() => expect(screen.getByText("Formato Histórico")).toBeTruthy());
      expect(h.contactRpcCalls).toHaveLength(1);
      expect(h.contactRpcCalls[0]).toEqual({
        p_account: "acct-1",
        p_phones: ["51942309277", "942309277"],
        p_limit: 101,
      });
      expect(h.orderQueries).toBe(0);
    });

    it("expands 15d -> 30d -> 90d and stops on the first historical match", async () => {
      h.rpcRows = [[], [], [{ contact_id: "ct-b1" }]];
      h.rows.order = [bsuidOnly("b1", "Historico")];
      render(<Harness />);
      await type("51942309277");
      await waitFor(() => expect(screen.getByText("Historico")).toBeTruthy());
      expect(h.rpcWindows).toHaveLength(3);
      expect(h.rpcWindows[0].p_after).toBeTruthy();
      expect(h.rpcWindows[0].p_before).toBeNull();
      expect(h.rpcWindows[1].p_before).toBe(h.rpcWindows[0].p_after);
      expect(h.rpcWindows[2].p_before).toBe(h.rpcWindows[1].p_after);
      expect(h.rpcWindows.every((w) => w.p_account === "acct-1")).toBe(true);
      expect(h.orderPhones[0]).toEqual(["51942309277", "942309277"]);
    });

    it("skips historical order fallback when the contact phone already matches directly", async () => {
      h.contactRpcRows = [{ contact_id: "ct-1" }];
      h.rows.order = [mk("1", "Directo", "51942309277")];
      render(<Harness />);
      await type("51942309277");
      await waitFor(() => expect(screen.getByText("Directo")).toBeTruthy());
      expect(h.orderQueries).toBe(0);
    });

    it("returns an exact order-phone match without running the broad timeout-prone branches", async () => {
      h.rpcRows = [[{ contact_id: "ct-b1" }]];
      h.rows.order = [bsuidOnly("b1", "Caso real")];
      h.failBroad = true;
      render(<Harness />);
      await type("51942309277");
      await waitFor(() => expect(screen.getByText("Caso real")).toBeTruthy());
      expect(h.orFilters).toHaveLength(0);
      expect(h.ilikePatterns).toHaveLength(0);
      expect(screen.queryByRole("alert")).toBeNull();
    });

    it("an order lookup failure is shown as an error, never as partial results", async () => {
      h.contactRpcRows = [];
      h.failOrders = true;
      render(<Harness />);
      await waitFor(() => expect(screen.queryByRole("alert")).toBeNull());
      await type("987654321");
      await waitFor(() => expect(screen.getByRole("alert")).toBeTruthy());
      expect(screen.queryByText("Ana")).toBeNull();
      h.failOrders = false; h.rpcWindows = []; h.rpcRows = [[{ contact_id: "ct-b1" }]]; h.rows.order = [bsuidOnly("b1", "Solo Bsuid")];
      fireEvent.click(screen.getByText("retry"));
      await waitFor(() => expect(screen.getByText("Solo Bsuid")).toBeTruthy());
    });

    it("the order matches respect the status filter", async () => {
      h.rpcRows = [[{ contact_id: "ct-b1" }]];
      h.rows.order = [{ ...bsuidOnly("b1", "Solo Bsuid"), status: "closed" } as Conversation];
      render(<Harness />);
      await type("987654321");
      await waitFor(() => expect(screen.getByText("Solo Bsuid")).toBeTruthy());
      fireEvent.click(screen.getByText("filterAll"));
      fireEvent.click(await screen.findByText("filterOpen"));
      await waitFor(() => expect(screen.queryByText("Solo Bsuid")).toBeNull());
    });
  });
});


// PERF-02 regression: verify no new requests are started after cancellation.
// Deferred requests intentionally ignore abort, simulating a backend which has already
// begun processing. This does not measure server-side cancellation or SQL performance.
describe("PERF-02 search load regression", () => {
  const resolve = async (p: typeof h.pending[number], rows: unknown[] = []) => {
    await act(async () => { p.resolve({ data: rows, error: null }); });
  };

  it("characterizes short free-text input: one character starts two parallel paged requests", async () => {
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("noConversations")).toBeTruthy());
    h.deferRanges = true;
    await type("a");
    await waitFor(() => expect(h.pending).toHaveLength(2));
    expect(h.pending.map(p => p.source).sort()).toEqual(["contact", "message"]);
    expect(h.pending.every(p => p.from === 0 && p.signal && !p.signal.aborted)).toBe(true);
    console.info("PERF01_SHORT_TERM=2_BRANCHES");
    for (const p of h.pending) await resolve(p);
  });

  it("characterizes fast input: three keystrokes in one debounce window start only two requests", async () => {
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("noConversations")).toBeTruthy());
    h.deferRanges = true;
    for (const value of ["a", "an", "ana"]) fireEvent.change(screen.getByPlaceholderText("searchPlaceholder"), { target: { value } });
    await waitFor(() => expect(h.pending).toHaveLength(2));
    expect(h.orFilters).toHaveLength(1);
    expect(h.ilikePatterns).toEqual(["%ana%"]);
    console.info("PERF01_DEBOUNCE=2_BRANCHES_FINAL_TERM_ONLY");
    for (const p of h.pending) await resolve(p);
  });

  it("characterizes overlapping slow searches: old requests receive abort and stale results never replace newer results", async () => {
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("noConversations")).toBeTruthy());
    h.deferRanges = true;
    await type("ana");
    await waitFor(() => expect(h.pending).toHaveLength(2));
    const old = h.pending.slice();
    await type("maria");
    await waitFor(() => expect(h.pending).toHaveLength(4));
    expect(old.every(p => p.signal?.aborted)).toBe(true);
    const current = h.pending.slice(2);
    expect(current.every(p => p.signal && !p.signal.aborted)).toBe(true);
    for (const p of current) await resolve(p, p.source === "contact" ? [mk("new", "Maria", "51900000001")] : []);
    await waitFor(() => expect(screen.getByText("Maria")).toBeTruthy());
    for (const p of old) await resolve(p, p.source === "contact" ? [mk("old", "Ana", "51900000002")] : []);
    expect(screen.getByText("Maria")).toBeTruthy();
    expect(screen.queryByText("Ana")).toBeNull();
    console.info("PERF01_OVERLAP=ABORT_SIGNAL_AND_STALE_RESULT_GUARD");
  });

  it("never starts another page after cancellation even if the in-flight page returns a full result", async () => {
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("noConversations")).toBeTruthy());
    h.deferRanges = true;
    await type("ana");
    await waitFor(() => expect(h.pending).toHaveLength(2));
    const old = h.pending.slice();
    await type("maria");
    await waitFor(() => expect(h.pending).toHaveLength(4));
    const current = h.pending.slice(2);
    for (const p of current) await resolve(p, p.source === "contact" ? [mk("new", "Maria", "51900000001")] : []);
    await waitFor(() => expect(screen.getByText("Maria")).toBeTruthy());
    const page = old.find(p => p.source === "contact")!;
    expect(page.signal?.aborted).toBe(true);
    await resolve(page, Array.from({ length: 1000 }, (_, i) => mk("old" + i, "Ana", "51900000002")));
    // The old request completed despite abort; no additional page is created.
    expect(h.pending).toHaveLength(4);
    await resolve(old.find(p => p.source === "message")!);
    expect(screen.getByText("Maria")).toBeTruthy();
    console.info("PERF02_CANCELLED_PAGE=NO_NEXT_PAGE");
  });
  it("aborts a pending sibling after a branch fails and keeps the error visible for retry", async () => {
    render(<Harness />);
    await waitFor(() => expect(screen.getByText("noConversations")).toBeTruthy());
    h.deferRanges = true;
    await type("ana");
    await waitFor(() => expect(h.pending).toHaveLength(2));
    const contact = h.pending.find(p => p.source === "contact")!;
    const message = h.pending.find(p => p.source === "message")!;
    await act(async () => { contact.resolve({ data: null, error: { message: "statement timeout" } }); });
    await waitFor(() => expect(screen.getByRole("alert")).toBeTruthy());
    expect(message.signal?.aborted).toBe(true);
    await resolve(message, Array.from({ length: 1000 }, (_, i) => mk("old" + i, "Ana", "51900000002")));
    expect(h.pending).toHaveLength(2);
    expect(screen.getByRole("alert")).toBeTruthy();
    h.deferRanges = false;
    h.rows.contact = [mk("retry", "Ana Recuperada", "51900000003")];
    fireEvent.click(screen.getByText("retry"));
    await waitFor(() => expect(screen.getByText("Ana Recuperada")).toBeTruthy());
    expect(screen.queryByRole("alert")).toBeNull();
    console.info("PERF02_FAILED_BRANCH=ABORT_SIBLING_AND_RETRY");
  });

});
