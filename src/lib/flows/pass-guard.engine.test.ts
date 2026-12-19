import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { createMemoryDb, type Row } from "./test-support/memory-db";

// The REAL runner over an in-memory database; only Meta and the recipient check are stubbed. What is asserted is what the customer would
// have received and how the run ended. The database is not real: no constraints, and the subflow functions are reproduced below.

const h = vi.hoisted(() => ({ db: null as unknown as ReturnType<typeof import("./test-support/memory-db").createMemoryDb>, sent: [] as string[] }));
vi.mock("./admin-client", () => ({ supabaseAdmin: () => h.db.client }));
vi.mock("@/lib/whatsapp/recipient", () => {
  class BsuidSendBlockedError extends Error { constructor(readonly code: string) { super(code); } }
  class ContactRecipientUnavailableError extends Error {}
  return { BsuidSendBlockedError, ContactRecipientUnavailableError, resolveContactTarget: vi.fn() };
});
vi.mock("./meta-send", () => ({
  engineSendText: vi.fn(async (a: { text: string }) => { h.sent.push(a.text); return { whatsapp_message_id: `wamid.${h.sent.length}` }; }),
  engineSendMedia: vi.fn(async (a: { link: string }) => { h.sent.push(a.link); return { whatsapp_message_id: `wamid.${h.sent.length}` }; }),
  engineSendInteractiveButtons: vi.fn(async () => { h.sent.push("buttons"); return { whatsapp_message_id: `wamid.${h.sent.length}` }; }),
  engineSendInteractiveList: vi.fn(async () => ({ whatsapp_message_id: "wamid.list" })),
}));

const ACCOUNT = "11111111-1111-4111-8111-111111111111";
const node = (flow: string, node_key: string, node_type: string, config: Row = {}): Row => ({ id: `${flow}:${node_key}`, flow_id: flow, node_key, node_type, config });
const text = (flow: string, key: string, body: string, next: string) => node(flow, key, "send_message", { text: body, next_node_key: next });

/** `nodes` may span several flows; "main" is the one the keyword starts. push/pop mimic migration 070 closely enough for the runner. */
function world(nodes: Row[]) {
  h.sent = [];
  const flowIds = [...new Set(nodes.map((n) => n.flow_id as string))];
  h.db = createMemoryDb(
    {
      flows: flowIds.map((id) => ({ id, account_id: ACCOUNT, user_id: "user-1", name: id, status: "active", trigger_type: id === "main" ? "keyword" : "manual", trigger_config: { keywords: ["info"] }, entry_node_id: "start" })),
      flow_nodes: nodes,
      contacts: [{ id: "contact-1", account_id: ACCOUNT, blocked: false, phone: "+10000000000", name: "sim" }],
      conversations: [{ id: "conv-1", account_id: ACCOUNT, contact_id: "contact-1" }],
      tags: [{ id: "tag-1", account_id: ACCOUNT }],
    },
    {
      rpc: {
        push_flow_subflow: (a) => {
          const r = h.db.table("flow_runs")[0];
          h.db.table("flow_run_subflow_frames").push({ flow_run_id: r.id, account_id: ACCOUNT, depth: h.db.table("flow_run_subflow_frames").length + 1, called_at: new Date().toISOString(), call_node_key: a.p_call_node_key, return_node_key: a.p_return_node_key, caller_flow_id: r.current_flow_id ?? r.flow_id, callee_flow_id: a.p_callee_flow_id, on_customer_reply: a.p_on_customer_reply });
          r.current_flow_id = a.p_callee_flow_id as string;
          return { data: { ok: true, entry_node_key: "start", depth: h.db.table("flow_run_subflow_frames").length } };
        },
        pop_flow_subflow: () => {
          const r = h.db.table("flow_runs")[0];
          const frame = h.db.table("flow_run_subflow_frames").pop()!;
          r.current_flow_id = h.db.table("flow_run_subflow_frames").length ? (frame.caller_flow_id as string) : null;
          return { data: { ok: true, return_node_key: frame.return_node_key } };
        },
        verify_flow_run_stack: () => ({ data: { ok: true } }),
      },
    },
  );
}

async function engine() { return import("./engine"); }
let inbound = 0;
async function dispatch(message: Row = { kind: "text", text: "info" }) {
  const { dispatchInboundToFlows } = await engine();
  return dispatchInboundToFlows({ accountId: ACCOUNT, userId: "user-1", contactId: "contact-1", conversationId: "conv-1", message: { meta_message_id: `in-${++inbound}`, ...message } as never, isFirstInboundMessage: false });
}
const run = () => h.db.tables.flow_runs[0];
const events = () => (h.db.tables.flow_run_events ?? []).map((e) => e.payload as Row);
const loopDetails = () => events().filter((p) => p?.reason === "advance_loop_safety_break").map((p) => p.detail);

const processDies = () => { delete (globalThis as { __flowBusyContacts?: unknown }).__flowBusyContacts; vi.resetModules(); };
beforeEach(() => { h.sent = []; processDies(); process.env.FLOW_SUBFLOW_EXECUTION_ACCOUNT_IDS = ACCOUNT; });
afterEach(() => { vi.useRealTimers(); delete process.env.FLOW_SUBFLOW_EXECUTION_ACCOUNT_IDS; });

describe("loops", () => {
  it("sends every message of a sequence longer than 64 nodes and completes", async () => {
    const chain = Array.from({ length: 90 }, (_, i) => text("main", `m${i}`, `msg ${i}`, i === 89 ? "end" : `m${i + 1}`));
    world([node("main", "start", "start", { next_node_key: "m0" }), ...chain, node("main", "end", "end")]);
    await dispatch();
    expect(h.sent).toEqual(Array.from({ length: 90 }, (_, i) => `msg ${i}`));
    expect(run()).toMatchObject({ status: "completed", end_reason: "end_node" });
  });
  it("without exit and with sends: each message goes out once", async () => {
    world([node("main", "start", "start", { next_node_key: "a" }), text("main", "a", "A", "b"), text("main", "b", "B", "a")]);
    await dispatch();
    expect(h.sent).toEqual(["A", "B"]);
    expect(run()).toMatchObject({ status: "failed", end_reason: "advance_loop_overflow" });
    expect(loopDetails()).toEqual(["repeated_send"]);
  });
  it("without exit and without sends: stops after a bounded number of visits", async () => {
    world([node("main", "start", "start", { next_node_key: "c" }), node("main", "c", "condition", { subject: "tag", operator: "present", subject_key: "tag-1", true_next: "c", false_next: "c" })]);
    await dispatch();
    expect(run()).toMatchObject({ status: "failed", end_reason: "advance_loop_overflow" });
    expect(loopDetails()).toEqual(["revisit_limit"]);
    expect(h.db.tables.flow_run_events.length).toBeLessThan(40);
  });
  it("repeats a condition, changes the state and leaves the loop normally", async () => {
    world([
      node("main", "start", "start", { next_node_key: "has" }),
      node("main", "has", "condition", { subject: "tag", operator: "present", subject_key: "tag-1", true_next: "bye", false_next: "mark" }),
      node("main", "mark", "set_tag", { mode: "add", tag_id: "tag-1", next_node_key: "has" }),
      text("main", "bye", "done", "end"), node("main", "end", "end"),
    ]);
    await dispatch();
    expect(h.sent).toEqual(["done"]);
    expect(run()).toMatchObject({ status: "completed", end_reason: "end_node" });
    expect(loopDetails()).toEqual([]);
  });
});

const sub = (flow: string, body: string): Row[] => [
  node(flow, "start", "start", { next_node_key: "say" }), text(flow, "say", body, "back"), node(flow, "back", "end", { scope: "subflow" }),
];
const call = (flow: string, key: string, target: string, next: string) => node(flow, key, "execute_flow", { target_flow_id: target, next_node_key: next });

describe("subflows", () => {
  it("the same subflow called twice in a row sends twice (two call nodes are two different places)", async () => {
    world([node("main", "start", "start", { next_node_key: "one" }), call("main", "one", "s", "two"), call("main", "two", "s", "end"), node("main", "end", "end"), ...sub("s", "S")]);
    await dispatch();
    expect(h.sent).toEqual(["S", "S"]);
    expect(run()).toMatchObject({ status: "completed" });
  });
  it("nested subflows that reuse the same node keys return in order", async () => {
    world([
      node("main", "start", "start", { next_node_key: "say" }), text("main", "say", "A", "c"), call("main", "c", "b", "after"), text("main", "after", "A2", "end"), node("main", "end", "end"),
      node("b", "start", "start", { next_node_key: "say" }), text("b", "say", "B", "c"), call("b", "c", "d", "after"), text("b", "after", "B2", "end"), node("b", "end", "end", { scope: "subflow" }),
      ...sub("d", "D"),
    ]);
    await dispatch();
    expect(h.sent).toEqual(["A", "B", "D", "B2", "A2"]);
    expect(run()).toMatchObject({ status: "completed" });
  });
  it("a caller that loops back onto its call node does not send the subflow again", async () => {
    world([node("main", "start", "start", { next_node_key: "one" }), call("main", "one", "s", "one"), ...sub("s", "S")]);
    await dispatch();
    expect(h.sent).toEqual(["S"]);
    expect(loopDetails()).toEqual(["repeated_send"]);
  });
});

/** start → buttons → (tap) → `media` files with a 3 s pause between each, like a product catalogue. */
function catalogue(media: number): Row[] {
  const nodes: Row[] = [node("main", "start", "start", { next_node_key: "ask" }), node("main", "ask", "send_buttons", { text: "?", buttons: [{ reply_id: "yes", title: "Yes", next_node_key: "f0" }] }), node("main", "end", "end")];
  for (let i = 0; i < media; i += 1) {
    nodes.push(node("main", `f${i}`, "send_media", { media_type: "image", media_url: `file-${i}`, next_node_key: i === media - 1 ? "end" : `d${i}` }));
    if (i < media - 1) nodes.push(node("main", `d${i}`, "delay", { seconds: 3, next_node_key: `f${i + 1}` }));
  }
  return nodes;
}
const tap = { kind: "interactive_reply", reply_id: "yes", reply_title: "Yes" };

describe("a long pass (70 files, 207 s of pauses)", () => {
  it("delivers every file, once, past the 180 s of the webhook lease", async () => {
    world(catalogue(70));
    await dispatch();
    vi.useFakeTimers();
    const startedAt = Date.now();
    const pass = dispatch(tap);
    await vi.advanceTimersByTimeAsync(206_000);
    expect(run().status).toBe("active");
    await vi.advanceTimersByTimeAsync(2_000);
    await pass;
    expect(Date.now() - startedAt).toBeGreaterThan(180_000);
    expect(h.sent).toEqual(["buttons", ...Array.from({ length: 70 }, (_, i) => `file-${i}`)]);
    expect(run()).toMatchObject({ status: "completed" });
  });
  it.each([
    ["a second tap on the same button", tap],
    ["a text message", { kind: "text", text: "cuanto cuesta" }],
  ])("%s while it is sending neither duplicates nor cuts the sequence, and is recorded", async (_label, message) => {
    world(catalogue(12));
    await dispatch();
    vi.useFakeTimers();
    const pass = dispatch(tap);
    await vi.advanceTimersByTimeAsync(7_000);
    const second = dispatch(message);
    const third = dispatch(message);
    await vi.advanceTimersByTimeAsync(120_000);
    await Promise.all([pass, second, third]);
    expect(h.sent).toEqual(["buttons", ...Array.from({ length: 12 }, (_, i) => `file-${i}`)]);
    expect(run()).toMatchObject({ status: "completed", reprompt_count: 0 });
    expect(events().filter((p) => p?.ignored_while_sending === true)).toHaveLength(2);
  });
  it("after a restart mid-pass, a new message re-sends none of the files", async () => {
    world(catalogue(12));
    await dispatch();
    vi.useFakeTimers();
    void dispatch(tap);
    await vi.advanceTimersByTimeAsync(7_000);
    vi.clearAllTimers(); // the process dies: the pass never continues
    processDies();       // and a new one starts with no memory of it
    const before = [...h.sent];
    await dispatch({ kind: "text", text: "hola" });
    expect(h.sent.filter((s) => s.startsWith("file-"))).toEqual(before.filter((s) => s.startsWith("file-")));
    expect(run().status).toBe("active"); // left for review: nothing resumes it by itself
  });

  it("recovery leaves alone a pass that is still walking, however old its cursor looks", async () => {
    // No question before the files: the stored cursor is still the entry node, which looks abandoned once it is old enough.
    const files = Array.from({ length: 12 }, (_, i) => [
      node("main", `w${i}`, "delay", { seconds: 3, next_node_key: `m${i}` }),
      text("main", `m${i}`, `file-${i}`, i === 11 ? "end" : `w${i + 1}`),
    ]).flat();
    world([node("main", "start", "start", { next_node_key: "w0" }), ...files, node("main", "end", "end")]);
    await engine(); // loaded before the clock is faked
    vi.useFakeTimers();
    const pass = dispatch();
    await vi.advanceTimersByTimeAsync(7_000);
    run().last_advanced_at = new Date(Date.now() - 10 * 60_000).toISOString();
    vi.resetModules(); // the recovery route is another bundle of the same process
    const { recoverStrandedRuns } = await engine();
    expect(await recoverStrandedRuns({ accountIds: [ACCOUNT], mode: "active" })).toMatchObject({ eligible: 1, skipped: 1, ambiguous: 0, unsafe: 0, resumed: 0 });
    expect(run().status).toBe("active");
    await vi.advanceTimersByTimeAsync(60_000);
    await pass;
    expect(run()).toMatchObject({ status: "completed" });
  });
});
