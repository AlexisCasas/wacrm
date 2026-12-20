import { randomUUID } from "node:crypto";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { createMemoryDb, type Row } from "./test-support/memory-db";

// The REAL dispatcher and runner over an in-memory database with lanes switched ON. No constraints and no transactions here: the
// promotion function is reproduced below, and the real one is proven in supabase/ci/flow-lanes-02-test.sql. Meta is simulated.

const h = vi.hoisted(() => ({ db: null as unknown as ReturnType<typeof import("./test-support/memory-db").createMemoryDb>, sent: [] as string[], failOn: "", unreadable: "", after: [] as string[] }));
vi.mock("./queued-downstream", () => ({
  runQueuedAutomations: async (_a: string, contact: string) => { h.after.push(`automations ${contact}`); },
  runQueuedAiReply: async (_a: string, contact: string) => { h.after.push(`ai ${contact}`); },
}));
vi.mock("./admin-client", () => ({ supabaseAdmin: () => h.db.client }));
vi.mock("@/lib/whatsapp/recipient", () => {
  class BsuidSendBlockedError extends Error { constructor(readonly code: string) { super(code); } }
  class ContactRecipientUnavailableError extends Error {}
  return { BsuidSendBlockedError, ContactRecipientUnavailableError, resolveContactTarget: vi.fn() };
});
vi.mock("./meta-send", () => ({
  engineSendText: vi.fn(async (a: { text: string }) => {
    if (a.text === h.failOn) throw new Error("simulated Meta rejection");
    h.sent.push(a.text);
    const wamid = `wamid.out.${randomUUID()}`;
    h.db.table("messages").push({ id: randomUUID(), conversation_id: CONV, sender_type: "bot", message_id: wamid, created_at: new Date().toISOString() });
    return { whatsapp_message_id: wamid };
  }),
  engineSendMedia: vi.fn(async () => ({ whatsapp_message_id: "wamid.media" })),
  engineSendInteractiveButtons: vi.fn(async (a: { bodyText?: string }) => {
    h.sent.push(a.bodyText ?? "buttons");
    const wamid = `wamid.btn.${randomUUID()}`;
    h.db.table("messages").push({ id: randomUUID(), conversation_id: CONV, sender_type: "bot", message_id: wamid, created_at: new Date().toISOString() });
    return { whatsapp_message_id: wamid };
  }),
  engineSendInteractiveList: vi.fn(async () => ({ whatsapp_message_id: "wamid.list" })),
}));

const ACCOUNT = "11111111-1111-4111-8111-111111111111";
const CONV = "22222222-2222-4222-8222-222222222222";
const PRODUCT = "33333333-3333-4333-8333-333333333333";
const DEST = "44444444-4444-4444-8444-444444444444";

const node = (flow: string, node_key: string, node_type: string, config: Row = {}): Row => ({ id: `${flow}:${node_key}`, flow_id: flow, node_key, node_type, config });
const text = (flow: string, key: string, body: string, next: string) => node(flow, key, "send_message", { text: body, next_node_key: next });
const set = (flow: string, key: string, field: string, value: string, next: string) => node(flow, key, "set_contact_field", { field: `custom:${field}`, value, next_node_key: next });
const flow = (id: string, keyword: string): Row => ({ id, account_id: ACCOUNT, user_id: "user", name: id, status: "active", trigger_type: "keyword", trigger_config: { keywords: [keyword], match_type: "contains" }, entry_node_id: "start" });

/** A product flow: says what it is, waits, and reminds only if the customer has not replied. */
const product = (id: string, value: string) => [
  node(id, "start", "start", { next_node_key: "mark" }), set(id, "mark", PRODUCT, value, "info"), text(id, "info", `info ${value}`, "wait"),
  node(id, "wait", "delay", { seconds: 3, next_node_key: "replied" }),
  node(id, "replied", "condition", { subject: "customer_activity", operator: "replied_after_reference", subject_key: "info", true_next: "end", false_next: "remind" }),
  text(id, "remind", `reminder ${value}`, "end"), node(id, "end", "end"),
];
/** The same, parked for hours: stays active between messages. */
const parkedProduct = (id: string, value: string) => [
  node(id, "start", "start", { next_node_key: "mark" }), set(id, "mark", PRODUCT, value, "info"), text(id, "info", `info ${value}`, "ask"),
  node(id, "ask", "collect_input", { prompt_text: `ask ${value}`, var_key: "a", next_node_key: "end" }), node(id, "end", "end"),
];
const destination = [node("cusco", "start", "start", { next_node_key: "mark" }), set("cusco", "mark", DEST, "Cusco", "say"), text("cusco", "say", "Agencias de Cusco", "end"), node("cusco", "end", "end")];

function world(products: Row[][], mode = "on") {
  h.sent = [];
  h.after = [];
  h.failOn = "";
  h.unreadable = "";
  const nodes = [...products.flat(), ...destination, node("gracias", "start", "start", { next_node_key: "say" }), text("gracias", "say", "De nada", "end"), node("gracias", "end", "end")];
  const ids = [...new Set(nodes.map((n) => n.flow_id as string))];
  h.db = createMemoryDb(
    {
      flows: ids.map((id) => flow(id, id)), flow_nodes: nodes,
      contacts: [{ id: "contact", account_id: ACCOUNT, blocked: false, phone: "+10000000000", name: "sim" }],
      conversations: [{ id: CONV, account_id: ACCOUNT, contact_id: "contact" }],
      custom_fields: [{ id: PRODUCT, account_id: ACCOUNT, field_name: "Producto" }, { id: DEST, account_id: ACCOUNT, field_name: "Destino" }],
      account_flow_followup_settings: [{ account_id: ACCOUNT, mode, product_field_id: PRODUCT, destination_field_id: DEST }],
    },
    {
      failSelect: (table) => (table === h.unreadable ? { message: "qa outage", code: "XX000" } : undefined),
      rpc: {
        flow_turn_acquire: () => ({ data: true }),
        flow_turn_renew: () => ({ data: true }),
        flow_followup_promote: (a) => {
          const runs = h.db.table("flow_runs");
          const next = runs.find((r) => r.id === a.p_run && r.lane === "follow_up_pending");
          if (!next) return { data: false };
          for (const r of runs) if (r.lane === "follow_up" && r.status === "active") Object.assign(r, { status: "paused_by_agent", end_reason: "followup_replaced" });
          if (next.status === "active") next.lane = "follow_up";
          return { data: true };
        },
      },
    },
  );
}

let n = 0;
async function say(body: string, wamid = `wamid.in.${++n}`, at = Date.now()) {
  const { dispatchInboundToFlows } = await import("./engine");
  h.db.table("messages").push({ id: randomUUID(), conversation_id: CONV, sender_type: "customer", message_id: wamid, created_at: new Date(at).toISOString() });
  return dispatchInboundToFlows({ accountId: ACCOUNT, userId: "user", contactId: "contact", conversationId: CONV, message: { kind: "text", text: body, meta_message_id: wamid }, isFirstInboundMessage: false });
}
const runs = (flowId: string) => h.db.table("flow_runs").filter((r) => r.flow_id === flowId);
const uses = () => h.db.table("flow_inbound_uses").map((u) => u.message_wamid);
const reasons = () => h.db.table("flow_run_events").map((e) => (e.payload as Row | null)?.reason).filter(Boolean);

/** Starts the product and lets `during` happen while it is inside its wait. */
async function productThen(during: () => Promise<unknown>) {
  await import("./engine");
  vi.useFakeTimers();
  vi.setSystemTime(new Date("2030-01-01T10:00:00Z"));
  // Stored before our first send's second: the opener is not a reply to what we send next.
  const pass = say("taladro", `wamid.open.${++n}`, Date.now() - 60_000);
  await vi.advanceTimersByTimeAsync(1_500);
  await during();
  await vi.advanceTimersByTimeAsync(10_000);
  await pass;
  expect(reasons()).not.toContain("condition_evaluation_failed"); // the reminder's fate below was DECIDED, not an error
}

beforeEach(() => {
  delete (globalThis as { __flowBusyContacts?: unknown }).__flowBusyContacts;
  vi.resetModules();
  process.env.FLOW_CUSTOMER_REPLY_CONDITION_ACCOUNT_IDS = ACCOUNT;
  process.env.FLOW_DURABLE_WAIT_EXECUTION_ACCOUNT_IDS = ACCOUNT;
});
afterEach(() => { vi.useRealTimers(); delete process.env.FLOW_CUSTOMER_REPLY_CONDITION_ACCOUNT_IDS; delete process.env.FLOW_DURABLE_WAIT_EXECUTION_ACCOUNT_IDS; });

describe("lane assignment", () => {
  it("a product flow is the follow-up from its creation; a destination flow is not", async () => {
    world([parkedProduct("taladro", "Taladro")]);
    await say("taladro");
    await say("cusco");
    expect(runs("taladro")[0]).toMatchObject({ lane: "follow_up", status: "active" });
    expect(runs("cusco")[0].lane).toBeUndefined();
  });
  it("another product replaces it once it has sent something", async () => {
    world([parkedProduct("taladro", "Taladro"), parkedProduct("sierra", "Sierra")]);
    await say("taladro");
    await say("sierra");
    expect(runs("taladro")[0]).toMatchObject({ status: "paused_by_agent", end_reason: "followup_replaced" });
    expect(runs("sierra")[0]).toMatchObject({ lane: "follow_up", status: "active" });
  });
  it("another product that cannot send keeps the old follow-up and records why", async () => {
    world([parkedProduct("taladro", "Taladro"), parkedProduct("sierra", "Sierra")]);
    await say("taladro");
    h.failOn = "info Sierra";
    await say("sierra");
    expect(runs("taladro")[0]).toMatchObject({ lane: "follow_up", status: "active" });
    expect(reasons()).toContain("followup_replacement_not_served");
  });
  it("the same product by literal value, in another flow, keeps the one in place", async () => {
    world([parkedProduct("taladro", "Taladro"), parkedProduct("oferta", "Taladro")]);
    await say("taladro");
    await say("oferta");
    expect(runs("oferta")).toHaveLength(0);
    expect(reasons()).toContain("followup_kept_same_product");
  });
  it("similar names are different products", async () => {
    world([parkedProduct("taladro", "Taladro"), parkedProduct("percutor", "Taladro percutor")]);
    await say("taladro");
    await say("percutor");
    expect(runs("percutor")[0]).toMatchObject({ lane: "follow_up" });
  });
  it("draining assigns nothing new", async () => {
    world([parkedProduct("taladro", "Taladro")], "draining");
    await say("taladro");
    expect(runs("taladro")[0].lane).toBeUndefined();
  });
});

describe("a destination answer and «replied»", () => {
  it("does not silence the product reminder", async () => {
    world([product("taladro", "Taladro")]);
    await productThen(() => say("cusco", "wamid.cusco"));
    expect(uses()).toEqual(["wamid.cusco"]);
    // Sent after the running pass, never in the middle of it; the reminder was decided while the answer was still waiting.
    expect(h.sent).toEqual(["info Taladro", "reminder Taladro", "Agencias de Cusco"]);
  });
  it("any other reply still silences it, including one that starts a flow that is not a destination", async () => {
    for (const body of ["lo quiero", "gracias"]) {
      world([product("taladro", "Taladro")]);
      await productThen(() => say(body));
      expect(uses()).toEqual([]);
      expect(h.sent).not.toContain("reminder Taladro");
    }
  });
  it("a destination answer AND a normal reply: silenced", async () => {
    world([product("taladro", "Taladro")]);
    await productThen(async () => { await say("cusco"); await say("lo quiero"); });
    expect(h.sent).not.toContain("reminder Taladro");
  });
  it("an ambiguous word that selects no destination flow counts as a reply", async () => {
    world([product("taladro", "Taladro")]);
    await productThen(() => say("cusc"));
    expect(uses()).toEqual([]);
    expect(h.sent).toEqual(["info Taladro"]);
  });
  it("a redelivered destination message is handled once and still does not count", async () => {
    world([product("taladro", "Taladro")]);
    await productThen(async () => { await say("cusco", "wamid.twice"); await say("cusco", "wamid.twice"); });
    expect(h.sent.filter((s) => s === "Agencias de Cusco")).toHaveLength(1);
    expect(h.sent).toContain("reminder Taladro");
  });
  it("without lanes «replied» is unchanged: the destination answer silences it", async () => {
    world([product("taladro", "Taladro")], "off");
    await productThen(() => say("cusco"));
    expect(uses()).toEqual([]);
    expect(h.sent).not.toContain("reminder Taladro");
  });
});

describe("«Detener seguimiento» and confirmed orders", () => {
  it("stops only the follow-up, and nothing more is sent for it", async () => {
    world([product("taladro", "Taladro")]);
    const { stopFollowUp } = await import("./lanes-behaviour");
    let stopped = 0;
    await productThen(async () => { stopped = await stopFollowUp(h.db.client as never, ACCOUNT, "contact"); });
    expect(stopped).toBe(1);
    expect(runs("taladro")[0]).toMatchObject({ status: "paused_by_agent", end_reason: "followup_stopped" });
    expect(h.sent).toEqual(["info Taladro"]);
  });
  it("leaves a main run alone", async () => {
    world([parkedProduct("taladro", "Taladro")]);
    await say("taladro");
    h.db.table("flow_runs").push({ id: "main-run", account_id: ACCOUNT, contact_id: "contact", status: "active", lane: "main" });
    const { stopFollowUp } = await import("./lanes-behaviour");
    expect(await stopFollowUp(h.db.client as never, ACCOUNT, "contact")).toBe(1);
    expect(h.db.table("flow_runs").find((r) => r.id === "main-run")!.status).toBe("active");
  });
});

describe("messages that arrive while another pass is sending", () => {
  const queue = () => h.db.table("flow_inbound_queue");
  const waiting = () => queue().filter((r) => r.state === "pending");
  it("is sent after the pass, not in the middle of it", async () => {
    world([product("taladro", "Taladro")]);
    let during: string[] = [];
    let outcome: unknown;
    await productThen(async () => { outcome = (await say("gracias")).outcome; during = [...h.sent]; expect(waiting()).toHaveLength(1); });
    expect(outcome).toBe("queued");
    expect(during).toEqual(["info Taladro"]);
    expect(h.sent).toEqual(["info Taladro", "De nada"]);
    expect(waiting()).toHaveLength(0);
  });
  it("keeps arrival order and handles a redelivery once", async () => {
    world([product("taladro", "Taladro")]);
    await productThen(async () => { await say("cusco", "wamid.a"); await say("gracias", "wamid.b"); await say("cusco", "wamid.a"); });
    expect(h.sent.filter((s) => s !== "reminder Taladro").slice(1)).toEqual(["Agencias de Cusco", "De nada"]);
    expect(h.sent.filter((s) => s === "Agencias de Cusco")).toHaveLength(1);
    expect(waiting()).toHaveLength(0);
  });
  it("a message that starts nothing is not queued: the running pass sees the reply at once", async () => {
    world([product("taladro", "Taladro")]);
    await productThen(async () => { await say("lo quiero"); expect(waiting()).toHaveLength(0); });
    expect(h.sent).toEqual(["info Taladro"]);
  });
  it("one that no flow ends up using goes on to automations and AI, once", async () => {
    world([parkedProduct("taladro", "Taladro")]);
    await say("taladro");
    const down = { conversationId: CONV, configOwnerUserId: "user", text: "hola", interactiveReplyId: null, automations: true, ai: { suppressWhenAutomationsActive: true } };
    queue().push({ account_id: ACCOUNT, contact_id: "other", message_wamid: "wamid.unused", input: { accountId: ACCOUNT, userId: "user", contactId: "other", conversationId: CONV, isFirstInboundMessage: false, message: { kind: "text", text: "hola", meta_message_id: "wamid.unused" } }, downstream: down, answers_run_id: null, answers_node_key: null, attempts: 0, state: "pending", stage: "flows", stage_started: false, serves_destination: false });
    const { drainDueFlowInbound } = await import("./engine");
    await drainDueFlowInbound();
    await drainDueFlowInbound();
    expect(h.after).toEqual(["automations other", "ai other"]);
    expect(queue()[0]).toMatchObject({ state: "done", input: {}, downstream: null });
  });
  it("a message that keeps failing is kept for review, never dropped", async () => {
    world([parkedProduct("taladro", "Taladro")]);
    await say("taladro");
    queue().push({ account_id: ACCOUNT, contact_id: "contact", message_wamid: "wamid.bad", input: { message: { kind: "text", text: "x", meta_message_id: "wamid.bad" } }, attempts: 5, state: "pending", stage: "flows", stage_started: false, serves_destination: false });
    const { drainDueFlowInbound } = await import("./engine");
    await drainDueFlowInbound();
    expect(queue()[0]).toMatchObject({ message_wamid: "wamid.bad", state: "review" });
  });
  it("left over by a process that died after starting it: not replayed", async () => {
    world([parkedProduct("taladro", "Taladro")]);
    await say("taladro", "wamid.started");
    const sent = h.sent.length;
    queue().push({ account_id: ACCOUNT, contact_id: "contact", message_wamid: "wamid.started", input: { accountId: ACCOUNT, userId: "user", contactId: "contact", conversationId: CONV, isFirstInboundMessage: false, message: { kind: "text", text: "taladro", meta_message_id: "wamid.started" } }, answers_run_id: null, answers_node_key: null, attempts: 1, state: "pending", stage: "flows", stage_started: true, downstream: null, serves_destination: false });
    const { drainDueFlowInbound } = await import("./engine");
    expect(await drainDueFlowInbound()).toEqual({ contacts: 1, handled: 1 });
    expect(h.sent).toHaveLength(sent);
    expect(waiting()).toHaveLength(0);
  });
});

describe("manual start and the follow-up's own destination question", () => {
  const start = async (flowId: string) => {
    const { startFlowManually } = await import("./engine");
    return startFlowManually({ accountId: ACCOUNT, initiatedByUserId: "agent", flowId, conversationId: CONV });
  };
  it("a manual start beside a follow-up adds a main flow and leaves the follow-up", async () => {
    world([parkedProduct("taladro", "Taladro")]);
    await say("taladro");
    expect(await start("cusco")).toMatchObject({ outcome: "started" });
    expect(runs("taladro")[0]).toMatchObject({ status: "active", lane: "follow_up" });
  });
  it("a manual start of another product replaces the follow-up once it has sent", async () => {
    world([parkedProduct("taladro", "Taladro"), parkedProduct("sierra", "Sierra")]);
    await say("taladro");
    await start("sierra");
    expect(runs("taladro")[0]).toMatchObject({ status: "paused_by_agent", end_reason: "followup_replaced" });
    expect(runs("sierra")[0]).toMatchObject({ lane: "follow_up" });
  });
  it("a manual start of the same product reports the follow-up in place and starts nothing", async () => {
    world([parkedProduct("taladro", "Taladro"), parkedProduct("oferta", "Taladro")]);
    await say("taladro");
    expect(await start("oferta")).toMatchObject({ outcome: "active_flow_exists", active_flow_id: "taladro" });
    expect(runs("oferta")).toHaveLength(0);
  });
  it("a manual start while another flow is sending starts nothing", async () => {
    world([product("taladro", "Taladro")]);
    let during: unknown;
    await productThen(async () => { during = await start("cusco"); });
    expect(during).toEqual({ outcome: "contact_busy" });
    expect(runs("cusco")).toHaveLength(0);
  });
  it("an answer to the follow-up's own destination question is not a reply to the product", async () => {
    // The follow-up's cursor is a question inside a flow that records the destination and no product.
    world([parkedProduct("taladro", "Taladro")]);
    await say("taladro");
    h.db.table("flow_nodes").push(
      { id: "where:ask", flow_id: "where", node_key: "ask", node_type: "collect_input", config: { prompt_text: "?", var_key: "d", next_node_key: "mark" } },
      set("where", "mark", DEST, "Cusco", "end"), node("where", "end", "end"),
    );
    Object.assign(runs("taladro")[0], { current_flow_id: "where", current_node_key: "ask" });
    await say("cusco centro", "wamid.where");
    expect(uses()).toContain("wamid.where");
  });
});

describe("the lane setting cannot be read", () => {
  const drain = async () => (await import("./engine")).drainDueFlowInbound();
  const queue = () => h.db.table("flow_inbound_queue");
  it.each(["on", "off"])("a process that never read it stores the message and sends nothing; after recovery it goes out once (%s)", async (mode) => {
    world([parkedProduct("taladro", "Taladro")], mode);
    h.unreadable = "account_flow_followup_settings";
    expect(await say("cusco", "wamid.outage")).toMatchObject({ consumed: true, outcome: "queued" });
    // however many passes run during the outage, no attempt is spent and nothing becomes «review»
    for (let i = 0; i < 8; i++) await drain();
    expect(h.sent).toEqual([]);
    expect(queue()[0]).toMatchObject({ state: "pending", attempts: 0 });
    h.unreadable = "";
    await drain();
    await drain();
    expect(h.sent).toHaveLength(1);
    expect(queue()[0].state).toBe("done");
  });
  it("cannot read and cannot store: the dispatch fails so the durable webhook keeps the message", async () => {
    world([parkedProduct("taladro", "Taladro")]);
    h.unreadable = "account_flow_followup_settings";
    const client = h.db.client as { from: (table: string) => object };
    const from = client.from.bind(client);
    client.from = (table) => (table === "flow_inbound_queue" ? Object.assign(from(table), { upsert: () => Promise.resolve({ data: null, error: { code: "XX000", message: "qa outage" } }) }) : from(table));
    await expect(say("cusco")).rejects.toThrow("flow_turn_unavailable");
    expect(h.sent).toEqual([]);
  });
  it("an account proven off keeps its behaviour", async () => {
    world([parkedProduct("taladro", "Taladro")], "off");
    expect(await say("cusco")).toMatchObject({ consumed: true });
    expect(h.sent).toHaveLength(1);
    expect(queue()).toHaveLength(0);
  });
});

describe("a payment reminder next to other flows", () => {
  /** Says what to pay and stays waiting on its own question. */
  const reminder = (id: string) => [
    node(id, "start", "start", { next_node_key: "say" }), text(id, "say", `info ${id}`, "ask"),
    node(id, "ask", "collect_input", { prompt_text: `ask ${id}`, var_key: "a", next_node_key: "end" }), node(id, "end", "end"),
  ];
  const buttons = (id: string) => [
    node(id, "start", "start", { next_node_key: "ask" }),
    node(id, "ask", "send_buttons", { text: `ask ${id}`, buttons: [{ reply_id: "yes", title: "Si", next_node_key: "done" }] }),
    text(id, "done", `done ${id}`, "end"), node(id, "end", "end"),
  ];
  const mark = (...ids: string[]) => h.db.table("flow_followup_roles").push(...ids.map((flow_id) => ({ account_id: ACCOUNT, flow_id, role: "payment_reminder" })));
  const state = (id: string) => `${runs(id)[0]?.lane ?? "main"}/${runs(id)[0]?.status}`;
  const start = async (flowId: string) => (await import("./engine")).startFlowManually({ accountId: ACCOUNT, initiatedByUserId: "agent", flowId, conversationId: CONV });

  it("product, reminder and a destination question live side by side", async () => {
    world([parkedProduct("taladro", "Taladro"), reminder("pago")]);
    mark("pago");
    await say("taladro");
    await say("pago");
    expect(state("pago")).toBe("reminder/active");
    await say("cusco");
    expect(h.sent).toContain("Agencias de Cusco");
    expect([state("taladro"), state("pago")]).toEqual(["follow_up/active", "reminder/active"]);
    expect(uses()).toHaveLength(1);
  });
  it("a second reminder never closes the one running", async () => {
    world([reminder("pago"), reminder("saldo")]);
    mark("pago", "saldo");
    await say("pago");
    await say("saldo");
    expect(state("pago")).toBe("reminder/active");
    expect(runs("saldo")).toHaveLength(0);
    expect(reasons()).toContain("reminder_kept");
  });
  it("two open questions and a text: neither takes it, both record it", async () => {
    world([parkedProduct("taladro", "Taladro"), reminder("pago")]);
    mark("pago");
    await say("taladro");
    await say("pago");
    const sent = h.sent.length;
    expect(await say("si claro")).toMatchObject({ consumed: false });
    expect(h.sent).toHaveLength(sent);
    expect([state("taladro"), state("pago")]).toEqual(["follow_up/active", "reminder/active"]);
    expect(reasons()).toContain("ambiguous_reply");
  });
  it("a tap goes to the question it quotes", async () => {
    world([buttons("uno"), buttons("dos")]);
    mark("dos");
    await say("uno");
    Object.assign(runs("uno")[0], { lane: "follow_up" });
    await say("dos");
    const quoted = h.db.table("messages").filter((m) => String(m.message_id).startsWith("wamid.btn"))[1];
    for (const id of ["uno", "dos"]) Object.assign(runs(id)[0], { last_prompt_message_id: h.db.table("messages").filter((m) => String(m.message_id).startsWith("wamid.btn"))[id === "uno" ? 0 : 1].id });
    const { dispatchInboundToFlows } = await import("./engine");
    await dispatchInboundToFlows({ accountId: ACCOUNT, userId: "user", contactId: "contact", conversationId: CONV, isFirstInboundMessage: false,
      message: { kind: "interactive_reply", reply_id: "yes", reply_title: "Si", meta_message_id: "wamid.tap", context_message_id: quoted.message_id as string } });
    expect(h.sent).toContain("done dos");
    expect(h.sent).not.toContain("done uno");
  });
  it("manual starts coexist with it in both directions", async () => {
    world([reminder("pago"), reminder("consulta")]);
    mark("pago");
    await say("consulta");
    expect(await start("pago")).toMatchObject({ outcome: "started" });
    expect([state("consulta"), state("pago")]).toEqual(["main/active", "reminder/active"]);
    expect(await start("pago")).toMatchObject({ outcome: "active_flow_exists", active_flow_id: "pago" });
  });
  it("one started before it was marked moves aside instead of being replaced", async () => {
    world([parkedProduct("taladro", "Taladro"), reminder("pago")]);
    await say("pago");
    Object.assign(runs("pago")[0], { wait_until: "2030-01-01T00:00:00Z", wait_node_key: "ask" });
    mark("pago");
    await say("cusco");
    expect(state("pago")).toBe("reminder/active");
    expect(h.sent).toContain("Agencias de Cusco");
  });
  it.each(["draining", "unreadable"])("a marked reminder still in the main lane is not replaced by a keyword (%s account)", async (mode) => {
    world([parkedProduct("taladro", "Taladro"), reminder("pago")], mode === "draining" ? "draining" : "on");
    mark("pago");
    await say("pago");
    if (mode === "draining") Object.assign(runs("pago")[0], { lane: "main" });
    else h.unreadable = "account_flow_followup_settings";
    Object.assign(runs("pago")[0], { wait_until: "2030-01-01T00:00:00Z", wait_node_key: runs("pago")[0].current_node_key });
    await say("taladro");
    expect(runs("pago")[0].status).toBe("active");
    expect(runs("taladro")).toHaveLength(0);
  });
  it("each explicit stop button stops only its own", async () => {
    world([parkedProduct("taladro", "Taladro"), reminder("pago")]);
    mark("pago");
    await say("taladro");
    await say("pago");
    const { stopFollowUp } = await import("./lanes-behaviour");
    const { stopReminder } = await import("./followup-roles");
    expect(await stopFollowUp(h.db.client as never, ACCOUNT, "contact")).toBe(1);
    expect(state("pago")).toBe("reminder/active");
    expect(await stopReminder(h.db.client as never, ACCOUNT, "contact")).toBe(1);
    expect(runs("pago")[0]).toMatchObject({ status: "paused_by_agent", end_reason: "reminder_stopped" });
  });
  it("«did not reply»: what another flow took does not count, a normal reply does", async () => {
    const { repliesAboutTheProduct } = await import("./lanes-behaviour");
    world([reminder("pago")]);
    h.db.table("flow_inbound_uses").push({ account_id: ACCOUNT, message_wamid: "w.price", use: "other_flow" });
    const replies = [{ id: "1", message_id: "w.price" }, { id: "2", message_id: "w.plain" }];
    expect((await repliesAboutTheProduct(h.db.client as never, ACCOUNT, replies, true)).map((r) => r.id)).toEqual(["2"]);
    expect(await repliesAboutTheProduct(h.db.client as never, ACCOUNT, replies)).toHaveLength(2);
  });
  it("an account without lanes starts a marked flow exactly as before", async () => {
    world([reminder("pago")], "off");
    mark("pago");
    await say("pago");
    expect(runs("pago")[0].lane).toBeUndefined();
  });
});

describe("draining", () => {
  it("a flow the database refuses for a contact with a run leaves the message to the later stages", async () => {
    world([parkedProduct("taladro", "Taladro")], "draining");
    const client = h.db.client as unknown as { from: (table: string) => { insert: (row: unknown) => unknown } };
    const from = client.from.bind(client);
    client.from = (table) => {
      const q = from(table);
      if (table === "flow_runs") q.insert = () => ({ select: () => ({ maybeSingle: async () => ({ data: null, error: { code: "23505", message: "duplicate key: flow_lane_draining" } }) }) });
      return q;
    };
    expect(await say("cusco")).toMatchObject({ consumed: false });
    expect(h.sent).toEqual([]);
  });
});
