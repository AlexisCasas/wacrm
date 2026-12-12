import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

// A single gateway 503 must not end a customer's run, nor silently lose a handoff. REAL runner over the in-memory database; only the
// failing calls are wrapped to answer like the gateway does ({ error, status: 503 }). Synthetic data only.

const h = vi.hoisted(() => ({ db: null as unknown }));
vi.mock("./admin-client", () => ({ supabaseAdmin: () => h.db }));

import { dispatchInboundToFlows } from "./engine";
import { createMemoryDb, type Row } from "./test-support/memory-db";

const GATEWAY = { data: null, error: { message: "upstream connect error" }, status: 503 };

function setup(o: { currentFlowId?: string | null; verifyFailures?: number; writeFailures?: number } = {}) {
  const current = o.currentFlowId ?? null;
  const graph = current ?? "flow-root";
  const mem = createMemoryDb({
    flows: [{ id: "flow-root", account_id: "acct", status: "active" }],
    flow_nodes: [
      { flow_id: graph, node_key: "ask", node_type: "send_buttons", config: { text: "Elige", buttons: [{ reply_id: "a", title: "A", next_node_key: "person" }] } },
      { flow_id: graph, node_key: "person", node_type: "handoff", config: {} },
    ],
    flow_runs: [{ id: "run-1", flow_id: "flow-root", current_flow_id: current, account_id: "acct", user_id: "u", contact_id: "ct", conversation_id: "cv", status: "active", current_node_key: "ask", wait_until: null, vars: {}, reprompt_count: 0, started_at: "2026-01-01T00:00:00Z" }],
    conversations: [{ id: "cv", status: "open" }],
    flow_run_events: [],
  });
  let verifyFailures = o.verifyFailures ?? 0;
  const verifyCalls = vi.fn();
  const failuresLeft: Record<string, number> = { flow_runs: o.writeFailures ?? 0, conversations: o.writeFailures ?? 0 };
  h.db = {
    from(name: string) {
      const query = mem.client.from(name);
      const update = query.update as (patch: Row) => unknown;
      query.update = (patch: Row) => {
        if (!patch.status || !(failuresLeft[name] > 0)) return update(patch);
        failuresLeft[name] -= 1;
        const failed = { eq: () => failed, then: (resolve: (r: unknown) => unknown) => Promise.resolve(GATEWAY).then(resolve) };
        return failed;
      };
      return query;
    },
    rpc(fn: string, args: Row) {
      if (fn !== "verify_flow_run_stack") return mem.client.rpc(fn, args);
      verifyCalls();
      if (verifyFailures > 0) { verifyFailures -= 1; return Promise.resolve(GATEWAY); }
      return Promise.resolve({ data: { ok: true }, error: null, status: 200 });
    },
  };
  return { mem, verifyCalls };
}

const tap = () => dispatchInboundToFlows({
  accountId: "acct", userId: "u", contactId: "ct", conversationId: "cv", isFirstInboundMessage: false,
  message: { kind: "interactive_reply", reply_id: "a", reply_title: "A", meta_message_id: "wamid.synthetic-1" },
});

beforeEach(() => { vi.spyOn(console, "warn").mockImplementation(() => {}); vi.spyOn(console, "error").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());

describe("flow runner and sporadic gateway 503", () => {
  it("retries the subflow stack check instead of failing the run", async () => {
    const { mem, verifyCalls } = setup({ currentFlowId: "flow-called", verifyFailures: 1 });
    await tap();
    expect(verifyCalls).toHaveBeenCalledTimes(2);
    expect(mem.table("flow_runs")[0]).toMatchObject({ status: "handed_off", end_reason: "handoff_node" });
  });

  it("still fails closed when the check keeps answering 503", async () => {
    const { mem, verifyCalls } = setup({ currentFlowId: "flow-called", verifyFailures: 99 });
    await tap();
    expect(verifyCalls).toHaveBeenCalledTimes(3);
    expect(mem.table("flow_runs")[0]).toMatchObject({ status: "failed", end_reason: "subflow_stack_invalid" });
  });

  it("retries the writes of a handoff, so the conversation is flagged and the run closed", async () => {
    const { mem } = setup({ writeFailures: 1 });
    await tap();
    expect(mem.table("conversations")[0]).toMatchObject({ status: "pending" });
    expect(mem.table("flow_runs")[0]).toMatchObject({ status: "handed_off" });
  });

  it("logs a handoff write that stays failed instead of swallowing it", async () => {
    setup({ writeFailures: 99 });
    await tap();
    expect(console.error).toHaveBeenCalledWith("[flows] handoff conversation update failed:", "upstream connect error");
    expect(console.error).toHaveBeenCalledWith("[flows] endRun failed:", "upstream connect error");
  });
});
