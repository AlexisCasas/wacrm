import { beforeEach, describe, expect, it, vi } from "vitest";

const h = vi.hoisted(() => ({
  access: { kind: "ok", visibleFrom: null } as { kind: string; visibleFrom: string | null },
  rows: [] as Array<{ contact_id: string | null; conversation_id: string | null }>,
  error: null as { code: string } | null,
  calls: [] as Array<[string, unknown]>,
  authCalls: 0,
  chat: { data: null, error: { code: "42501" } } as { data: Array<{ conversation_id: string }> | null; error: { code: string } | null },
}));
// No chat was derived here: the plain cutoff applies (the exception is covered in lib/orders/derived-visibility.test.ts).
vi.mock('@/lib/orders/derived-visibility', () => ({ derivedVisibleOrderIds: async () => [] }))
vi.mock("@/lib/auth/account", () => ({
  getCurrentAccount: async () => {
    h.authCalls++;
    return { accountId: "tenant-1", userId: "user-1", supabase: {
      rpc: async (name: string, args: { p_account: string; p_document: string }) => {
        h.calls.push([name, `${args.p_account}:${args.p_document}`]);
        return h.chat;
      },
      from: () => {
        const query: Record<string, unknown> = {};
        const chain = () => query;
        query.select = chain;
        query.eq = (name: string, value: unknown) => { h.calls.push([name, value]); return query; };
        query.gte = (name: string, value: unknown) => { h.calls.push([name, value]); return query; };
        query.order = chain;
        query.limit = () => Promise.resolve({ data: h.rows, error: h.error });
        return query;
      },
    } };
  },
  toErrorResponse: () => new Response(null, { status: 500 }),
}));
vi.mock("@/lib/orders/confirmed-orders", () => ({
  resolveConfirmedOrdersAccess: async () => h.access,
}));
import { POST } from "./route";

const req = (dni: unknown, headers: Record<string, string> = {}) =>
  new Request("https://crm.example.test/api/inbox/confirmed-dni-search", {
    method: "POST", headers: { "content-type": "application/json", origin: "https://crm.example.test", ...headers },
    body: JSON.stringify({ dni }),
  });

describe("confirmed DNI Inbox lookup", () => {
  beforeEach(() => {
    h.access = { kind: "ok", visibleFrom: null };
    h.rows = []; h.error = null; h.calls = []; h.authCalls = 0;
    h.chat = { data: null, error: { code: "42501" } };
  });
  it("rejects empty or malformed identifiers without a database query", async () => {
    for (const dni of ["", "   ", null, 12345678, "1234567x", "%1234567", "12 34", "1".repeat(513)]) {
      expect((await POST(req(dni))).status).toBe(400);
    }
    expect(h.authCalls).toBe(0);
  });
  it("blocks requests from other origins", async () => {
    expect((await POST(req("12345678", { origin: "https://attacker.invalid" }))).status).toBe(403);
    expect(h.authCalls).toBe(0);
  });
  it("enforces confirmed-orders access before looking up a DNI", async () => {
    h.access = { kind: "forbidden", visibleFrom: null };
    expect((await POST(req("12345678"))).status).toBe(403);
    expect(h.calls.map(([name]) => name)).toEqual(["search_chat_documents"]);
  });
  it("searches chat documents when the account has no confirmed orders access", async () => {
    h.access = { kind: "disabled", visibleFrom: null };
    h.chat = { data: [{ conversation_id: "conv-chat" }], error: null };
    const response = await POST(req("01234567"));
    expect(await response.json()).toEqual({ contact_ids: [], conversation_ids: ["conv-chat"], orders_found: 0, truncated: false, chat_found: 1 });
    expect(h.calls).toEqual([["search_chat_documents", "tenant-1:01234567"]]);
  });
  it("adds chat results to confirmed orders without duplicates", async () => {
    h.rows = [{ contact_id: "contact-a", conversation_id: "conv-a" }];
    h.chat = { data: [{ conversation_id: "conv-a" }, { conversation_id: "conv-b" }], error: null };
    const data = await (await POST(req("12345678"))).json();
    expect(data.conversation_ids).toEqual(["conv-a", "conv-b"]);
    expect(data.orders_found).toBe(1);
  });
  it("fails closed on an unexpected chat lookup error", async () => {
    h.chat = { data: null, error: { code: "57014" } };
    expect((await POST(req("12345678"))).status).toBe(500);
  });
  it("queries exact DNI and tenant, returning only opaque conversation/contact identifiers", async () => {
    h.rows = [{contact_id:"contact-a",conversation_id:"conv-a"},{contact_id:"contact-a",conversation_id:"conv-a"}];
    h.access = { kind: "ok", visibleFrom: "2026-12-01T00:00:00Z" };
    const response = await POST(req("01234567"));
    expect(response.status).toBe(200);
    expect(h.calls).toContainEqual(["account_id","tenant-1"]);
    expect(h.calls).toContainEqual(["dni","01234567"]);
    expect(h.calls).toContainEqual(["confirmed_at","2026-12-01T00:00:00Z"]);
    expect(await response.json()).toEqual({contact_ids:["contact-a"],conversation_ids:["conv-a"],orders_found:2,truncated:false});
    expect(response.headers.get("cache-control")).toBe("no-store, private");
  });
  it.each(["12345678", "001234567", "1234567890", "123456789012", " 001234567 "])("accepts a variable-length document %s without losing leading zeros", async (dni) => {
    const response = await POST(req(dni));
    expect(response.status).toBe(200);
    expect(h.calls).toContainEqual(["dni", dni.trim()]);
    expect(h.calls).toContainEqual(["account_id", "tenant-1"]);
  });
  it("caps results and announces truncation", async () => {
    h.rows = Array.from({length:51},(_,i)=>({contact_id:`contact-${i}`,conversation_id:null}));
    const response = await POST(req("12345678"));
    const data = await response.json();
    expect(data.orders_found).toBe(50);
    expect(data.truncated).toBe(true);
    expect(data.contact_ids).toHaveLength(50);
  });
});
