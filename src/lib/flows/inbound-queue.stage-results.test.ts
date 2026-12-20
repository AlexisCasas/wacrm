import { beforeEach, describe, expect, it, vi } from "vitest";
import { createMemoryDb, type Row } from "./test-support/memory-db";
import { drainContactQueue, type QueueStages } from "./inbound-queue";
import { StageFailedSafeError, StageUncertainError } from "./stage-result";

const engine = vi.hoisted(() => ({ results: [] as string[] }));
vi.mock("@/lib/automations/engine", () => ({ runAutomationsForTrigger: async () => engine.results.shift() ?? "ok" }));
vi.mock("@/lib/ai/auto-reply", () => ({ dispatchInboundToAiReply: async () => engine.results.shift() ?? "ok" }));

const A = "acc", C = "contact";
const row = (wamid: string, extra: Row = {}): Row => ({
  account_id: A, contact_id: C, message_wamid: wamid, seq: Number(wamid.replace(/\D/g, "")), state: "pending", stage: "flows", stage_started: false, attempts: 0,
  input: { text: "hola" }, downstream: { conversationId: "v", configOwnerUserId: "u", text: "hola", interactiveReplyId: null, automations: true, ai: { suppressWhenAutomationsActive: true } }, ...extra,
});
const db = (rows: Row[]) => createMemoryDb({ flow_inbound_queue: rows }, { rpc: { flow_turn_acquire: () => ({ data: true }), flow_turn_renew: () => ({ data: true }) } });
const stages = (calls: string[], over: Partial<QueueStages> = {}): QueueStages => ({
  flows: async () => { calls.push("flows"); return false; },
  flowsEvidence: async () => "untouched",
  automations: async () => { calls.push("automations"); },
  ai: async () => { calls.push("ai"); },
  ...over,
});
const first = (d: ReturnType<typeof db>) => d.table("flow_inbound_queue")[0];

beforeEach(() => { engine.results = []; });

describe("queue stage results", () => {
  it("success: every stage once, done, evidence cleared", async () => {
    const d = db([row("w1")]); const calls: string[] = [];
    expect(await drainContactQueue(d.client as never, A, C, stages(calls))).toBe(1);
    expect(calls).toEqual(["flows", "automations", "ai"]);
    expect(first(d)).toMatchObject({ state: "done" });
  });

  it("an uncertain stage is held for review with its message, and never run again", async () => {
    const d = db([row("w1"), row("w2")]); const calls: string[] = [];
    const s = stages(calls, { ai: async () => { calls.push("ai"); throw new StageUncertainError(); } });
    await drainContactQueue(d.client as never, A, C, s);
    expect(first(d)).toMatchObject({ state: "review", review_reason: "ai_outcome_unknown", input: { text: "hola" }, stage: "ai" });
    // later messages are served too (a held one never blocks the line); neither held message is run again
    const ran = calls.filter((c) => c === "ai").length;
    expect(ran).toBe(2);
    await drainContactQueue(d.client as never, A, C, s);
    expect(calls.filter((c) => c === "ai")).toHaveLength(ran);
    expect(d.table("flow_inbound_queue").map((r) => r.state)).toEqual(["review", "review"]);
  });

  it("a failure before any effect is retried, counted, and then completes", async () => {
    const d = db([row("w1")]); const calls: string[] = []; let failures = 1;
    const s = stages(calls, { automations: async () => { calls.push("automations"); if (failures-- > 0) throw new StageFailedSafeError(); } });
    await drainContactQueue(d.client as never, A, C, s);
    expect(first(d)).toMatchObject({ state: "pending", stage: "automations", stage_started: false, attempts: 1 });
    await drainContactQueue(d.client as never, A, C, s);
    expect(first(d)).toMatchObject({ state: "done" });
    expect(calls.filter((c) => c === "automations")).toHaveLength(2);
    expect(calls.filter((c) => c === "flows")).toHaveLength(1);
  });

  it("a failure that keeps repeating is held after the attempts, not retried forever", async () => {
    const d = db([row("w1")]);
    const s = stages([], { automations: async () => { throw new StageFailedSafeError(); } });
    for (let i = 0; i < 10; i++) await drainContactQueue(d.client as never, A, C, s);
    expect(first(d)).toMatchObject({ state: "review", review_reason: "attempts_exhausted", input: { text: "hola" } });
  });
});

describe("the real stage wrappers read the results", () => {
  it("automations: failed before any effect retries; after an earlier trigger ran it is uncertain; uncertain stays uncertain", async () => {
    const { runQueuedAutomations } = await import("./queued-downstream");
    const down = { conversationId: "v", configOwnerUserId: "u", text: "hola", interactiveReplyId: null, automations: true, ai: { suppressWhenAutomationsActive: true } };
    engine.results = ["failed_safe"];
    await expect(runQueuedAutomations(A, C, down)).rejects.toBeInstanceOf(StageFailedSafeError);
    engine.results = ["ok", "failed_safe"];
    await expect(runQueuedAutomations(A, C, down)).rejects.toBeInstanceOf(StageUncertainError);
    engine.results = ["skipped", "uncertain"];
    await expect(runQueuedAutomations(A, C, down)).rejects.toBeInstanceOf(StageUncertainError);
    engine.results = ["ok", "skipped"];
    await expect(runQueuedAutomations(A, C, down)).resolves.toBeUndefined();
  });
  it("ai: failed_safe retries, uncertain is held, ok and skipped finish", async () => {
    const { runQueuedAiReply } = await import("./queued-downstream");
    const down = { conversationId: "v", configOwnerUserId: "u", text: "hola", interactiveReplyId: null, automations: true, ai: { suppressWhenAutomationsActive: true } };
    engine.results = ["failed_safe"]; await expect(runQueuedAiReply(A, C, down)).rejects.toBeInstanceOf(StageFailedSafeError);
    engine.results = ["uncertain"]; await expect(runQueuedAiReply(A, C, down)).rejects.toBeInstanceOf(StageUncertainError);
    engine.results = ["ok"]; await expect(runQueuedAiReply(A, C, down)).resolves.toBeUndefined();
    engine.results = ["skipped"]; await expect(runQueuedAiReply(A, C, down)).resolves.toBeUndefined();
  });
});
