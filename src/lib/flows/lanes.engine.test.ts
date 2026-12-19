import { beforeEach, describe, expect, it, vi } from "vitest";
import { createMemoryDb, type Row } from "./test-support/memory-db";

// The REAL dispatcher over an in-memory database (no constraints: the database side of lanes is proven in supabase/ci/flow-lanes-01-*).
// Lane rows are written by hand here: nothing in the application assigns a lane yet.

const h = vi.hoisted(() => ({ db: null as unknown as ReturnType<typeof import("./test-support/memory-db").createMemoryDb>, sent: [] as string[] }));
vi.mock("./admin-client", () => ({ supabaseAdmin: () => h.db.client }));
vi.mock("@/lib/whatsapp/recipient", () => {
  class BsuidSendBlockedError extends Error { constructor(readonly code: string) { super(code); } }
  class ContactRecipientUnavailableError extends Error {}
  return { BsuidSendBlockedError, ContactRecipientUnavailableError, resolveContactTarget: vi.fn() };
});
vi.mock("./meta-send", () => ({
  engineSendText: vi.fn(async (a: { text: string }) => { h.sent.push(a.text); return { whatsapp_message_id: `wamid.${h.sent.length}` }; }),
  engineSendMedia: vi.fn(async () => ({ whatsapp_message_id: "wamid.media" })),
  engineSendInteractiveButtons: vi.fn(async () => { h.sent.push("buttons"); return { whatsapp_message_id: "wamid.btn" }; }),
  engineSendInteractiveList: vi.fn(async () => ({ whatsapp_message_id: "wamid.list" })),
}));

import { dispatchInboundToFlows } from "./engine";
import { splitByLane } from "./lanes";

const node = (flow: string, node_key: string, node_type: string, config: Row = {}): Row => ({ id: `${flow}:${node_key}`, flow_id: flow, node_key, node_type, config });
const flow = (id: string, keyword: string): Row => ({ id, account_id: "acct", user_id: "user", name: id, status: "active", trigger_type: "keyword", trigger_config: { keywords: [keyword] }, entry_node_id: "start" });
const FLOWS = [flow("product", "taladro"), flow("dest", "cusco")];
const NODES = [
  node("product", "start", "start", { next_node_key: "ask" }),
  node("product", "ask", "send_buttons", { text: "?", buttons: [{ reply_id: "more", title: "More", next_node_key: "offer" }] }),
  node("product", "offer", "send_message", { text: "offer", next_node_key: "end" }),
  node("product", "end", "end"),
  node("product", "wait", "delay", { amount: 1, unit: "hours", next_node_key: "offer" }),
  node("product", "input", "collect_input", { prompt_text: "name?", var_key: "n", next_node_key: "offer" }),
  node("dest", "start", "start", { next_node_key: "say" }),
  node("dest", "say", "send_message", { text: "Agencias de Cusco", next_node_key: "end" }),
  node("dest", "end", "end"),
];
const followUp = (cursor: string, extra: Row = {}): Row => ({
  id: "fu", flow_id: "product", account_id: "acct", user_id: "user", contact_id: "ct", conversation_id: "cv", status: "active", lane: "follow_up",
  current_node_key: cursor, current_flow_id: null, wait_until: null, wait_node_key: null, vars: {}, reprompt_count: 0, started_at: "2026-01-01T00:00:00Z", ...extra,
});
const parked = () => followUp("wait", { wait_until: "2099-01-01T00:00:00Z", wait_node_key: "wait" });

function world(runs: Row[]) {
  h.sent = [];
  h.db = createMemoryDb({ flows: FLOWS, flow_nodes: NODES, flow_runs: runs, contacts: [{ id: "ct", account_id: "acct", blocked: false, phone: "+10000000000", name: "sim" }], conversations: [{ id: "cv", account_id: "acct", contact_id: "ct" }] });
}
let n = 0;
const send = (message: Row) => dispatchInboundToFlows({ accountId: "acct", userId: "user", contactId: "ct", conversationId: "cv", message: { meta_message_id: `in-${++n}`, ...message } as never, isFirstInboundMessage: false });
const say = (text: string) => send({ kind: "text", text });
const fu = () => h.db.table("flow_runs").find((r) => r.id === "fu")!;
const others = () => h.db.table("flow_runs").filter((r) => r.id !== "fu");
const evidence = () => h.db.table("flow_run_events").filter((e) => e.flow_run_id === "fu" && e.event_type === "reply_received").map((e) => e.payload as Row);

beforeEach(() => { h.sent = []; });

describe("lane split", () => {
  it("treats a row without the column as main and ignores a pending follow-up", () => {
    const rows = [{ id: "p", lane: "follow_up_pending" }, { id: "m" }, { id: "f", lane: "follow_up" }] as never[];
    expect(splitByLane(rows)).toMatchObject({ main: { id: "m" }, followUp: { id: "f" } });
  });
});

describe("a follow-up beside other flows", () => {
  it("a destination keyword starts its own run and leaves the follow-up exactly where it was", async () => {
    world([parked()]);
    expect(await say("cusco")).toMatchObject({ consumed: true });
    expect(h.sent).toEqual(["Agencias de Cusco"]);
    expect(fu()).toMatchObject({ status: "active", current_node_key: "wait", wait_until: "2099-01-01T00:00:00Z" });
    expect(others()).toHaveLength(1);
    expect(evidence()).toHaveLength(1);
    expect(evidence()[0]).not.toHaveProperty("during_wait");
  });
  it("a message no flow wants is recorded on the parked follow-up as a spontaneous reply, and not consumed", async () => {
    world([parked()]);
    expect(await say("gracias")).toMatchObject({ consumed: false });
    expect(evidence()).toMatchObject([{ during_wait: true, lane: "follow_up" }]);
    expect(fu().status).toBe("active");
    expect(others()).toHaveLength(0);
  });
  it("a tap on the follow-up's own button advances it, even with a main run open", async () => {
    world([followUp("ask"), { ...followUp("input"), id: "main-run", lane: "main" }]);
    await send({ kind: "interactive_reply", reply_id: "more", reply_title: "More" });
    expect(h.sent).toEqual(["offer"]);
    expect(fu()).toMatchObject({ status: "completed" });
    expect(others()[0]).toMatchObject({ status: "active", current_node_key: "input" });
  });
  it("with no main run, a follow-up that is asking receives the answer", async () => {
    world([followUp("input")]);
    await say("Ana");
    expect(h.sent).toEqual(["offer"]);
    expect(fu()).toMatchObject({ status: "completed", vars: { n: "Ana" } });
  });
  it("a redelivered message is handled once", async () => {
    world([parked()]);
    const message = { kind: "text", text: "cusco", meta_message_id: "same" };
    await send(message);
    expect(await send(message)).toMatchObject({ outcome: "duplicate_inbound_ignored" });
    expect(h.sent).toEqual(["Agencias de Cusco"]);
  });
});

describe("accounts without lanes (every account today)", () => {
  it.each([["with the column", { lane: "main" }], ["before the migration", {}]])("%s: a keyword still replaces a parked run", async (_label, lane) => {
    const run = parked();
    delete run.lane;
    world([{ ...run, ...lane }]);
    await say("cusco");
    expect(h.sent).toEqual(["Agencias de Cusco"]);
    expect(fu()).toMatchObject({ status: "paused_by_agent", end_reason: "replaced_by_keyword_flow" });
    expect(evidence()).toHaveLength(0);
    expect(others()[0]).not.toHaveProperty("lane");
  });
});
