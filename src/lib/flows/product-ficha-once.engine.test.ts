import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

// ROS-10: a product flow sends its ficha only while the contact's "Producto" field is empty. Configuration only (one `condition`
// node before the first step); this drives the REAL runner over an in-memory database with the exact node shape applied in
// production. Meta is stubbed at the send functions. All data is synthetic.

const h = vi.hoisted(() => ({ db: null as unknown, sendMediaMessage: vi.fn(), sendTextMessage: vi.fn() }));
vi.mock("./admin-client", () => ({ supabaseAdmin: () => h.db }));
vi.mock("@/lib/whatsapp/send-message", () => ({ resolveOutboundTransport: () => "meta" }));
vi.mock("@/lib/whatsapp/encryption", () => ({ decrypt: (v: string) => v }));
vi.mock("@/lib/whatsapp/meta-api", async (orig) => ({
  ...(await orig<Record<string, unknown>>()),
  sendMediaMessage: (...a: unknown[]) => h.sendMediaMessage(...a),
  sendTextMessage: (...a: unknown[]) => h.sendTextMessage(...a),
}));

import { dispatchInboundToFlows, startFlowManually } from "./engine";
import { createMemoryDb, type Row } from "./test-support/memory-db";
import { resetBsuidScopeCache } from "@/lib/whatsapp/bsuid-flow-auth";

const ACC = "aaaaaaaa-aaaa-4bbb-8ccc-000000000001";
const PRODUCT = "b1000000-0000-4000-8000-000000000001";
const DEST = "b2000000-0000-4000-8000-000000000002";
const A = "c1000000-0000-4000-8000-000000000001"; // start -> guard -> set -> send
const B = "c4000000-0000-4000-8000-000000000004"; // no start node: the guard is the entry
const C = "c5000000-0000-4000-8000-000000000005"; // sends a text BEFORE writing the field
const CUSCO = "c2000000-0000-4000-8000-000000000002";
const PN = "1000000000000001";
const WABA = "1000000000000002";

const flow = (id: string, keyword: string, entry_node_id: string, extra: Row = {}): Row => ({ id, account_id: ACC, user_id: "u-1", status: "active", trigger_type: "keyword", trigger_config: { keywords: [keyword], ...extra }, entry_node_id, created_at: "2026-01-01T00:00:00Z", fallback_policy: { on_exhaust: "handoff", max_reprompts: 2, on_timeout_hours: 24, on_unknown_reply: "reprompt" } });
const N = (flow_id: string) => (node_key: string, node_type: string, config: Row): Row => ({ flow_id, node_key, node_type, config });
const a = N(A), b = N(B), c = N(C), cusco = N(CUSCO);
const guard = (n: ReturnType<typeof N>, true_next: string) =>
  n("if_else", "condition", { subject: "contact_field", subject_key: `custom:${PRODUCT}`, operator: "absent", value: "", case_sensitive: false, true_next, false_next: "end" });
const set = (n: ReturnType<typeof N>, value: string, next: string) => n("set", "set_contact_field", { field: `custom:${PRODUCT}`, value, next_node_key: next });
const nodes: Row[] = [
  a("start", "start", { next_node_key: "if_else" }), guard(a, "set"), set(a, "Producto A", "m1"),
  a("m1", "send_message", { text: "A1", next_node_key: "d1" }), a("d1", "delay", { seconds: 5, next_node_key: "m2" }),
  a("m2", "send_message", { text: "A2", next_node_key: "end" }), a("end", "end", {}),
  guard(b, "set"), set(b, "Producto B", "m1"), b("m1", "send_message", { text: "B1", next_node_key: "end" }), b("end", "end", {}),
  c("start", "start", { next_node_key: "if_else" }), guard(c, "m1"), c("m1", "send_message", { text: "C1", next_node_key: "set" }),
  set(c, "Producto C", "m2"), c("m2", "send_message", { text: "C2", next_node_key: "end" }), c("end", "end", {}),
  cusco("start", "start", { next_node_key: "set" }), cusco("set", "set_contact_field", { field: `custom:${DEST}`, value: "Cusco", next_node_key: "m" }),
  cusco("m", "send_message", { text: "Agencias de Cusco", next_node_key: "end" }), cusco("end", "end", {}),
];

let mem: ReturnType<typeof createMemoryDb>;
function setup(o: { value?: string; phone?: string; authorized?: string[] } = {}) {
  const t = (n: string) => mem.table(n);
  const authorized = o.authorized ?? [A, B, C, CUSCO];
  mem = createMemoryDb({
    flows: [flow(A, "info producto a", "start"), flow(B, "info producto b", "if_else"), flow(C, "info producto c", "start"), flow(CUSCO, "cusco", "start", { match_type: "word" })],
    flow_nodes: nodes,
    contacts: [{ id: "ct-1", account_id: ACC, name: "Cliente Sintético", phone: o.phone ?? "+51900000001", phone_optional: false, blocked: false }],
    contact_identities: [{ id: "i1", account_id: ACC, contact_id: "ct-1", kind: "bsuid", value: "PE.SYNTHETIC0001", superseded_at: null }],
    conversations: [{ id: "cv-1", account_id: ACC, user_id: "u-1", contact_id: "ct-1" }],
    whatsapp_config: [{ account_id: ACC, phone_number_id: PN, waba_id: WABA, access_token: "token" }],
    custom_fields: [{ id: PRODUCT, account_id: ACC, field_name: "Producto" }, { id: DEST, account_id: ACC, field_name: "Destino" }],
    contact_custom_values: o.value === undefined ? [] : [{ contact_id: "ct-1", custom_field_id: PRODUCT, value: o.value }],
    flow_deferred_destination_settings: [{ account_id: ACC, enabled: true, product_field_id: PRODUCT, destination_field_id: DEST }],
    contact_automation_settings: [], flow_deferred_destinations: [], messages: [], flow_run_events: [], flow_runs: [],
    bsuid_flow_settings: [{ account_id: ACC, flows_enabled: true }],
    bsuid_pilot_scopes: [{ account_id: ACC, phone_number_id: PN, waba_id: WABA, enabled: true }],
  }, { rpc: {
    audit_bsuid_event: () => ({ data: null, error: null }),
    bsuid_flow_scope: () => ({ data: authorized, error: null }),
    bsuid_flow_send_check: (args) => {
      const run = t("flow_runs").find((r) => r.id === args.p_run_id);
      return { data: run && authorized.includes(String(run.flow_id)) ? "ok" : "flow_not_authorized", error: null };
    },
    flow_deferred_destination_claim: () => {
      if (t("flow_runs").some((r) => r.status === "active")) return { data: [], error: null };
      const next = t("flow_deferred_destinations").find((r) => (r.status ?? "pending") === "pending");
      if (!next) return { data: [], error: null };
      Object.assign(next, { status: "claimed" });
      return { data: [next], error: null };
    },
  } });
  h.db = mem.client;
  resetBsuidScopeCache();
}

let seq = 0;
const inbound = (text: string) =>
  dispatchInboundToFlows({ accountId: ACC, userId: "u-1", contactId: "ct-1", conversationId: "cv-1", message: { kind: "text", text, meta_message_id: `wamid.IN${++seq}` }, isFirstInboundMessage: false });
async function run<T>(p: Promise<T>): Promise<T> {
  await vi.advanceTimersByTimeAsync(60_000);
  return p;
}
const say = (text: string) => run(inbound(text));
const manual = (flowId: string) => run(startFlowManually({ accountId: ACC, initiatedByUserId: "u-1", flowId, conversationId: "cv-1" }));
const texts = () => h.sendTextMessage.mock.calls.map((x) => (x[0] as { text: string }).text);
const product = () => mem.table("contact_custom_values").find((r) => r.custom_field_id === PRODUCT)?.value;
const clearProduct = () => {
  const rows = mem.table("contact_custom_values");
  const i = rows.findIndex((r) => r.custom_field_id === PRODUCT);
  if (i >= 0) rows.splice(i, 1);
};

beforeEach(() => {
  vi.useFakeTimers(); vi.setSystemTime(new Date("2026-12-16T12:00:00Z"));
  vi.stubEnv("NEXT_PUBLIC_SUPABASE_URL", "https://supabase.example.test");
  vi.stubEnv("FLOW_CUSTOM_CONDITIONS_ACCOUNT_IDS", ACC);
  vi.stubEnv("WHATSAPP_BSUID_PILOT", "");
  h.sendMediaMessage.mockReset().mockResolvedValue({ messageId: "wamid.MEDIA" });
  h.sendTextMessage.mockReset().mockImplementation(async () => ({ messageId: `wamid.OUT${h.sendTextMessage.mock.calls.length}` }));
  vi.spyOn(console, "error").mockImplementation(() => {}); vi.spyOn(console, "warn").mockImplementation(() => {});
});
afterEach(() => { vi.useRealTimers(); vi.unstubAllEnvs(); vi.restoreAllMocks(); });

describe("ROS-10: ficha only while Producto is empty", () => {
  it("empty field: writes it and sends the whole ficha", async () => {
    setup();
    await say("info producto a");
    expect(texts()).toEqual(["A1", "A2"]);
    expect(product()).toBe("Producto A");
  });

  it("an empty string counts as empty", async () => {
    setup({ value: "" });
    await say("info producto a");
    expect(texts()).toEqual(["A1", "A2"]);
  });

  it.each([["the same product", "Producto A"], ["another product", "Producto Z"]])("filled with %s: nothing is sent, the value stays", async (_label, value) => {
    setup({ value });
    const r = await say("info producto a");
    expect(r.consumed).toBe(true);
    expect(texts()).toEqual([]);
    expect(product()).toBe(value);
    expect(mem.table("flow_runs")[0]).toMatchObject({ status: "completed", end_reason: "end_node" });
  });

  it("asking again, or for another product, is blocked until the value is cleared by hand", async () => {
    setup();
    await say("info producto a");
    await say("info producto a");
    await say("info producto b");
    expect(texts()).toEqual(["A1", "A2"]);
    clearProduct();
    await say("info producto b");
    expect(texts()).toEqual(["A1", "A2", "B1"]);
    expect(product()).toBe("Producto B");
  });

  it.each([["a flow without start node", B, "info producto b", ["B1"]], ["a flow that sends before writing the field", C, "info producto c", ["C1", "C2"]]])(
    "%s is guarded too", async (_label, _id, phrase, expected) => {
      setup();
      await say(phrase);
      await say(phrase);
      expect(texts()).toEqual(expected);
    });

  it("manual start with a value reports started and sends nothing; after clearing it sends", async () => {
    setup({ value: "Producto Z" });
    expect(await manual(A)).toMatchObject({ outcome: "started" });
    expect(texts()).toEqual([]);
    clearProduct();
    expect(await manual(A)).toMatchObject({ outcome: "started" });
    expect(texts()).toEqual(["A1", "A2"]);
  });

  it("a ficha that fails after writing the field stays blocked until cleared", async () => {
    setup();
    h.sendTextMessage.mockRejectedValueOnce(new Error("socket hang up"));
    await say("info producto a");
    expect(mem.table("flow_runs")[0]).toMatchObject({ status: "failed", end_reason: "send_text_failed" });
    expect(product()).toBe("Producto A");
    await say("info producto a");
    expect(h.sendTextMessage).toHaveBeenCalledTimes(1);
    clearProduct();
    await say("info producto a");
    expect(h.sendTextMessage).toHaveBeenCalledTimes(3);
  });

  it("hidden-number contact with an authorized flow: same rule, sent to the BSUID", async () => {
    setup({ phone: "" });
    await say("info producto a");
    await say("info producto a");
    expect(texts()).toEqual(["A1", "A2"]);
    expect(h.sendTextMessage.mock.calls.every((x) => JSON.stringify((x[0] as { to: unknown }).to).includes("PE.SYNTHETIC0001"))).toBe(true);
  });

  it("hidden-number contact without authorization: blocked as today, field untouched", async () => {
    setup({ phone: "", authorized: [] });
    expect(await manual(A)).toMatchObject({ outcome: "bsuid_flow_not_authorized" });
    expect(texts()).toEqual([]);
    expect(product()).toBeUndefined();
  });

  it("ROS-09A: a destination asked for during a ficha is still served after it", async () => {
    setup();
    const first = inbound("info producto a");
    await vi.advanceTimersByTimeAsync(1_000);
    expect(await inbound("cusco")).toMatchObject({ outcome: "destination_deferred" });
    await run(first);
    expect(texts()).toEqual(["A1", "A2", "Agencias de Cusco"]);
  });

  it("a blocked ficha does not get in the way of a later destination", async () => {
    setup({ value: "Producto Z" });
    await say("info producto a");
    await say("cusco");
    expect(texts()).toEqual(["Agencias de Cusco"]);
  });
});
