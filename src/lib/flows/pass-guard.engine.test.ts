import { beforeEach, describe, expect, it, vi } from "vitest";
import { createMemoryDb, type Row } from "./test-support/memory-db";

// The REAL runner over an in-memory database; only Meta and the recipient check are stubbed. What is asserted is what the customer would
// have received and how the run ended.

const h = vi.hoisted(() => ({ db: null as unknown as { client: unknown; tables: Record<string, Array<Record<string, unknown>>> }, sent: [] as string[] }));
vi.mock("./admin-client", () => ({ supabaseAdmin: () => h.db.client }));
vi.mock("@/lib/whatsapp/recipient", () => {
  class BsuidSendBlockedError extends Error { constructor(readonly code: string) { super(code); } }
  class ContactRecipientUnavailableError extends Error {}
  return { BsuidSendBlockedError, ContactRecipientUnavailableError, resolveContactTarget: vi.fn() };
});
vi.mock("./meta-send", () => ({
  engineSendText: vi.fn(async (a: { text: string }) => { h.sent.push(a.text); return { whatsapp_message_id: `wamid.${h.sent.length}` }; }),
  engineSendMedia: vi.fn(async () => ({ whatsapp_message_id: "wamid.media" })),
  engineSendInteractiveButtons: vi.fn(async () => ({ whatsapp_message_id: "wamid.btn" })),
  engineSendInteractiveList: vi.fn(async () => ({ whatsapp_message_id: "wamid.list" })),
}));

import { dispatchInboundToFlows } from "./engine";

const node = (node_key: string, node_type: string, config: Row = {}): Row => ({ id: node_key, flow_id: "flow-1", node_key, node_type, config });

function world(nodes: Row[]) {
  h.sent = [];
  h.db = createMemoryDb({
    flows: [{ id: "flow-1", account_id: "acct-1", user_id: "user-1", name: "long", status: "active", trigger_type: "keyword", trigger_config: { keywords: ["info"] }, entry_node_id: "start" }],
    flow_nodes: nodes,
    contacts: [{ id: "contact-1", account_id: "acct-1", blocked: false, phone: "+10000000000", name: "sim" }],
    conversations: [{ id: "conv-1", account_id: "acct-1", contact_id: "contact-1" }],
  });
}
const dispatch = () => dispatchInboundToFlows({ accountId: "acct-1", userId: "user-1", contactId: "contact-1", conversationId: "conv-1", message: { kind: "text", text: "info", meta_message_id: "in-1" }, isFirstInboundMessage: false });
const run = () => h.db.tables.flow_runs[0];
const loopErrors = () => (h.db.tables.flow_run_events ?? []).filter((e) => (e.payload as Row | undefined)?.reason === "advance_loop_safety_break");

beforeEach(() => { h.sent = []; });

describe("one advance pass", () => {
  it("sends every message of a sequence longer than 64 nodes and completes", async () => {
    const chain = Array.from({ length: 90 }, (_, i) => node(`m${i}`, "send_message", { text: `msg ${i}`, next_node_key: i === 89 ? "end" : `m${i + 1}` }));
    world([node("start", "start", { next_node_key: "m0" }), ...chain, node("end", "end")]);
    await dispatch();
    expect(h.sent).toEqual(Array.from({ length: 90 }, (_, i) => `msg ${i}`));
    expect(run()).toMatchObject({ status: "completed", end_reason: "end_node" });
    expect(loopErrors()).toHaveLength(0);
  });
  it("cuts a real loop the first time it closes, so nothing is sent twice", async () => {
    world([node("start", "start", { next_node_key: "a" }), node("a", "send_message", { text: "A", next_node_key: "b" }), node("b", "send_message", { text: "B", next_node_key: "a" })]);
    await dispatch();
    expect(h.sent).toEqual(["A", "B"]);
    expect(run()).toMatchObject({ status: "failed", end_reason: "advance_loop_overflow" });
    expect(loopErrors()).toHaveLength(1);
    expect(loopErrors()[0].payload).toMatchObject({ detail: "cycle" });
  });
});
