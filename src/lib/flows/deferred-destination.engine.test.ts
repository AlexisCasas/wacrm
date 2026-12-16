import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

// ROS-09A: the REAL runner and senders over an in-memory database; Meta is stubbed at the send functions. The claim function is SQL
// (migration 20270204000000) and its gates are exercised against PostgreSQL by supabase/ci/flow-deferred-destination-test.sql: the
// stand-in below only reproduces what these engine tests need (wait for the source run, one claim at a time, last destination).

const h = vi.hoisted(() => ({ db: null as unknown, sendMediaMessage: vi.fn(), sendTextMessage: vi.fn() }));
vi.mock("./admin-client", () => ({ supabaseAdmin: () => h.db }));
vi.mock("@/lib/whatsapp/send-message", () => ({ resolveOutboundTransport: () => "meta" }));
vi.mock("@/lib/whatsapp/encryption", () => ({ decrypt: (v: string) => v }));
vi.mock("@/lib/whatsapp/meta-api", async (orig) => ({
  ...(await orig<Record<string, unknown>>()),
  sendMediaMessage: (...a: unknown[]) => h.sendMediaMessage(...a),
  sendTextMessage: (...a: unknown[]) => h.sendTextMessage(...a),
}));

import { dispatchInboundToFlows, serveDueDeferredDestinations } from "./engine";
import { createMemoryDb, type Row } from "./test-support/memory-db";
import { resetBsuidScopeCache } from "@/lib/whatsapp/bsuid-flow-auth";

const ACC = "aaaaaaaa-aaaa-4bbb-8ccc-000000000001";
const PRODUCT = "b1000000-0000-4000-8000-000000000001";
const DEST = "b2000000-0000-4000-8000-000000000002";
const FICHA = "c1000000-0000-4000-8000-000000000001";
const CUSCO = "c2000000-0000-4000-8000-000000000002";
const PIURA = "c3000000-0000-4000-8000-000000000003";
const PN = "1000000000000001";
const WABA = "1000000000000002";

const flow = (id: string, trigger_config: Row, created_at: string): Row => ({ id, account_id: ACC, user_id: "u-1", status: "active", trigger_type: "keyword", trigger_config, entry_node_id: "start", created_at, fallback_policy: { on_exhaust: "handoff", max_reprompts: 2, on_timeout_hours: 24, on_unknown_reply: "reprompt" } });
const N = (flow_id: string) => (node_key: string, node_type: string, config: Row): Row => ({ flow_id, node_key, node_type, config });
const ficha = N(FICHA), cusco = N(CUSCO), piura = N(PIURA);
const destNodes = (n: ReturnType<typeof N>, city: string) => [
  n("start", "start", { next_node_key: "set" }),
  n("set", "set_contact_field", { field: `custom:${DEST}`, value: city, next_node_key: "m" }),
  n("m", "send_message", { text: `Agencias de ${city}`, next_node_key: "end" }),
  n("end", "end", {}),
];
const nodes: Row[] = [
  ficha("start", "start", { next_node_key: "set" }),
  ficha("set", "set_contact_field", { field: `custom:${PRODUCT}`, value: "Producto sintético", next_node_key: "m1" }),
  ficha("m1", "send_message", { text: "ficha 1", next_node_key: "d1" }),
  ficha("d1", "delay", { seconds: 5, next_node_key: "m2" }),
  ficha("m2", "send_message", { text: "ficha 2", next_node_key: "d2" }),
  ficha("d2", "delay", { seconds: 5, next_node_key: "m3" }),
  ficha("m3", "send_message", { text: "ficha 3", next_node_key: "end" }),
  ficha("end", "end", {}),
  ...destNodes(cusco, "Cusco"),
  ...destNodes(piura, "Piura"),
];

let mem: ReturnType<typeof createMemoryDb>;
function setup(o: { enabled?: boolean; phone?: string; authorized?: string[]; paused?: boolean } = {}) {
  const t = (n: string) => mem.table(n);
  const authorized = o.authorized ?? [FICHA, CUSCO, PIURA];
  mem = createMemoryDb({
    flows: [
      flow(FICHA, { keywords: ["info producto"] }, "2026-01-01T00:00:00Z"),
      flow(CUSCO, { keywords: ["cusco"], match_type: "word" }, "2026-01-02T00:00:00Z"),
      flow(PIURA, { keywords: ["piura"], match_type: "word" }, "2026-01-03T00:00:00Z"),
    ],
    flow_nodes: nodes,
    contacts: [{ id: "ct-1", account_id: ACC, name: "Cliente Sintético", phone: o.phone ?? "+51900000001", phone_optional: false, blocked: false }],
    contact_identities: [{ id: "i1", account_id: ACC, contact_id: "ct-1", kind: "bsuid", value: "PE.SYNTHETIC0001", superseded_at: null }],
    conversations: [{ id: "cv-1", account_id: ACC, user_id: "u-1", contact_id: "ct-1" }],
    whatsapp_config: [{ account_id: ACC, phone_number_id: PN, waba_id: WABA, access_token: "token" }],
    custom_fields: [{ id: PRODUCT, account_id: ACC, field_name: "Producto" }, { id: DEST, account_id: ACC, field_name: "Destino" }],
    contact_automation_settings: o.paused ? [{ account_id: ACC, contact_id: "ct-1", keyword_automations_paused: true }] : [],
    flow_deferred_destination_settings: o.enabled === false ? [] : [{ account_id: ACC, enabled: true, product_field_id: PRODUCT, destination_field_id: DEST }],
    flow_deferred_destinations: [], contact_custom_values: [], messages: [], flow_run_events: [], flow_runs: [],
    bsuid_flow_settings: [{ account_id: ACC, flows_enabled: true }],
    bsuid_pilot_scopes: [{ account_id: ACC, phone_number_id: PN, waba_id: WABA, enabled: true }],
  }, { rpc: {
    audit_bsuid_event: () => ({ data: null, error: null }),
    bsuid_flow_scope: () => ({ data: authorized, error: null }),
    bsuid_flow_send_check: (a) => {
      const run = t("flow_runs").find((r) => r.id === a.p_run_id);
      return { data: run && authorized.includes(String(run.flow_id)) ? "ok" : "flow_not_authorized", error: null };
    },
    flow_deferred_destination_claim: () => {
      const open = t("flow_deferred_destinations").filter((r) => (r.status ?? "pending") === "pending");
      open.slice(0, -1).forEach((r) => Object.assign(r, { status: "skipped" })); // last one asked wins
      open.splice(0, open.length - 1);
      if (t("flow_runs").some((r) => r.status === "active")) return { data: [], error: null };
      const next = open.find((r) => t("flow_runs").some((s) => s.id === r.source_run_id && s.status === "completed" && s.end_reason === "end_node"));
      if (!next) return { data: [], error: null };
      Object.assign(next, { status: "claimed" });
      return { data: [next], error: null };
    },
  } });
  h.db = mem.client;
  process.env.WHATSAPP_BSUID_PILOT = "";
  resetBsuidScopeCache();
}

const dispatch = (text: string, id: string, restrict?: string[]) =>
  dispatchInboundToFlows({ accountId: ACC, userId: "u-1", contactId: "ct-1", conversationId: "cv-1", message: { kind: "text", text, meta_message_id: id }, isFirstInboundMessage: false, ...(restrict ? { restrictToFlowIds: restrict } : {}) });

/** Starts the product flow, sends `replies` while it is in its first delay, then lets everything finish. */
async function duringFicha(replies: Array<[string, string]>, restrict?: string[]) {
  const first = dispatch("info producto", "wamid.FICHA", restrict);
  await vi.advanceTimersByTimeAsync(1_000);
  const results = [];
  for (const [text, id] of replies) results.push(await dispatch(text, id, restrict));
  await vi.advanceTimersByTimeAsync(60_000);
  await first;
  return results;
}
const texts = () => h.sendTextMessage.mock.calls.map((c) => (c[0] as { text: string }).text);
const queue = () => mem.table("flow_deferred_destinations");

beforeEach(() => {
  vi.useFakeTimers(); vi.setSystemTime(new Date("2026-12-16T12:00:00Z"));
  vi.stubEnv("NEXT_PUBLIC_SUPABASE_URL", "https://supabase.example.test");
  h.sendMediaMessage.mockReset().mockResolvedValue({ messageId: "wamid.MEDIA" });
  h.sendTextMessage.mockReset().mockImplementation(async () => ({ messageId: `wamid.OUT${h.sendTextMessage.mock.calls.length}` }));
  vi.spyOn(console, "error").mockImplementation(() => {}); vi.spyOn(console, "warn").mockImplementation(() => {});
});
afterEach(() => { vi.useRealTimers(); vi.unstubAllEnvs(); vi.restoreAllMocks(); delete process.env.WHATSAPP_BSUID_PILOT; });

describe("destination asked for while the product flow is sending", () => {
  it("is served once, after the whole product flow", async () => {
    setup();
    const [r] = await duringFicha([["Quiero envío a Cusco", "wamid.D1"]]);
    expect(r).toMatchObject({ consumed: true, outcome: "destination_deferred" });
    expect(texts()).toEqual(["ficha 1", "ficha 2", "ficha 3", "Agencias de Cusco"]);
    expect(queue()).toHaveLength(1);
    expect(queue()[0]).toMatchObject({ status: "started", source_message_id: "wamid.D1", target_flow_id: CUSCO });
    expect(JSON.stringify(queue())).not.toContain("Quiero");
  });

  it("the same webhook event twice starts one destination flow", async () => {
    setup();
    await duringFicha([["Cusco", "wamid.D1"], ["Cusco", "wamid.D1"]]);
    expect(texts().filter((x) => x === "Agencias de Cusco")).toHaveLength(1);
    expect(queue()).toHaveLength(1);
  });

  it("several messages no longer exhaust the fallback and cut the product flow", async () => {
    setup();
    await duringFicha([["Cusco", "wamid.D1"], ["cusco porfa", "wamid.D2"], ["a Cusco", "wamid.D3"]]);
    expect(texts()).toEqual(["ficha 1", "ficha 2", "ficha 3", "Agencias de Cusco"]);
    expect(mem.table("flow_runs")[0].status).toBe("completed");
  });

  it("two different destinations: only the last one asked is served", async () => {
    setup();
    await duringFicha([["Cusco", "wamid.D1"], ["mejor Piura", "wamid.D2"]]);
    expect(texts()).toEqual(["ficha 1", "ficha 2", "ficha 3", "Agencias de Piura"]);
    expect(queue().map((r) => r.status)).toEqual(["skipped", "started"]);
  });

  it("unknown or ambiguous destination: nothing is recorded and the old behaviour applies", async () => {
    setup();
    const [a, b] = await duringFicha([["para Marte", "wamid.D1"], ["Cusco o Piura", "wamid.D2"]]);
    expect([a.outcome, b.outcome]).toEqual(["fallback_fired", "fallback_fired"]);
    expect(queue()).toHaveLength(0);
  });

  it("an agent takes over during the product flow: nothing more is sent", async () => {
    setup();
    const first = dispatch("info producto", "wamid.FICHA");
    await vi.advanceTimersByTimeAsync(1_000);
    await dispatch("Cusco", "wamid.D1");
    Object.assign(mem.table("flow_runs")[0], { status: "paused_by_agent", end_reason: "agent_replied" });
    await vi.advanceTimersByTimeAsync(60_000);
    await first;
    expect(texts()).toEqual(["ficha 1"]);
  });

  it("a failed product flow (uncertain outcome) is never followed by an automatic send", async () => {
    setup();
    h.sendTextMessage.mockReset().mockResolvedValueOnce({ messageId: "wamid.OUT1" }).mockRejectedValue(new Error("socket hang up"));
    await duringFicha([["Cusco", "wamid.D1"]]);
    await serveDueDeferredDestinations();
    expect(h.sendTextMessage).toHaveBeenCalledTimes(2);
    expect(mem.table("flow_runs")).toHaveLength(1);
  });

  it("keyword automations paused: nothing is recorded", async () => {
    setup({ paused: true });
    const first = dispatch("info producto", "wamid.FICHA");
    await first;
    expect(queue()).toHaveLength(0);
    expect(mem.table("flow_runs")).toHaveLength(0);
  });

  it("hidden-number contact with authorized flows: served to the BSUID", async () => {
    setup({ phone: "" });
    await duringFicha([["Cusco", "wamid.D1"]], [FICHA, CUSCO, PIURA]);
    expect(texts()).toContain("Agencias de Cusco");
    expect(h.sendTextMessage.mock.calls.every((c) => JSON.stringify((c[0] as { to: unknown }).to).includes("PE.SYNTHETIC0001"))).toBe(true);
  });

  it("hidden-number contact without authorization for the destination: blocked as today", async () => {
    setup({ phone: "", authorized: [FICHA] });
    await duringFicha([["Cusco", "wamid.D1"]], [FICHA]);
    expect(texts()).toEqual(["ficha 1", "ficha 2", "ficha 3"]);
    expect(queue()).toHaveLength(0);
  });

  it("recovery: a pending request whose product flow already completed is served by the scheduler, only once", async () => {
    setup();
    mem.table("flow_runs").push({ id: "run-old", account_id: ACC, contact_id: "ct-1", flow_id: FICHA, status: "completed", end_reason: "end_node" });
    queue().push({ id: "q1", account_id: ACC, contact_id: "ct-1", conversation_id: "cv-1", source_run_id: "run-old", source_message_id: "wamid.D1", target_flow_id: CUSCO, status: "pending", created_at: new Date().toISOString() });
    const first = serveDueDeferredDestinations();
    await vi.advanceTimersByTimeAsync(60_000);
    expect(await first).toEqual({ contacts: 1, started: 1 });
    expect(await serveDueDeferredDestinations()).toEqual({ contacts: 0, started: 0 });
    expect(texts()).toEqual(["Agencias de Cusco"]);
  });

  it("without an enabled settings row the behaviour is unchanged", async () => {
    setup({ enabled: false });
    const [r] = await duringFicha([["Cusco", "wamid.D1"]]);
    expect(r).toMatchObject({ consumed: true, outcome: "fallback_fired" });
    expect(queue()).toHaveLength(0);
    expect(texts()).toEqual(["ficha 1", "ficha 2", "ficha 3"]);
  });
});
