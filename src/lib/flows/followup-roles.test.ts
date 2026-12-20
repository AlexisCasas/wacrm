import { describe, expect, it } from "vitest";
import { pauseRunsForSellerMessage } from "./followup-roles";
import { createMemoryDb } from "./test-support/memory-db";

const run = (id: string, flow_id: string, lane: string, extra: Record<string, unknown> = {}) => ({ id, account_id: "a", contact_id: "c", flow_id, lane, status: "active", ...extra });
const world = (marked: string[]) => createMemoryDb({
  flow_followup_roles: marked.map((flow_id) => ({ account_id: "a", flow_id, role: "payment_reminder" })),
  flow_runs: [run("pay", "payment", "main"), run("follow", "drill", "follow_up")],
});
const status = (db: ReturnType<typeof world>) => db.table("flow_runs").map((r) => r.status);

// What stops is decided inside the database (supabase/ci/flow-reminder-test.sql); here, only what the app does with the answer.
const answering = (error: { code: string; message: string } | null) => {
  const db = world([]);
  const calls: string[] = [];
  return { db, calls, client: { from: db.client.from, rpc: async (fn: string) => { calls.push(fn); return { error }; } } as never };
};
describe("a seller's message", () => {
  it("is decided by the database in one call", async () => {
    const h = answering(null);
    expect(await pauseRunsForSellerMessage(h.client, "a", "c")).toBeNull();
    expect(h.calls).toEqual(["flow_pause_for_seller"]);
    expect(status(h.db)).toEqual(["active", "active"]);
  });
  it("without the migration stops every active run, as before", async () => {
    const h = answering({ code: "PGRST202", message: "missing" });
    await pauseRunsForSellerMessage(h.client, "a", "c");
    expect(status(h.db)).toEqual(["paused_by_agent", "paused_by_agent"]);
  });
  it("a database error stops nothing on a guess", async () => {
    const h = answering({ code: "XX000", message: "down" });
    expect(await pauseRunsForSellerMessage(h.client, "a", "c")).toMatchObject({ code: "XX000" });
    expect(status(h.db)).toEqual(["active", "active"]);
  });
});

describe("stopReminder records who stopped it", () => {
  it("writes the actor and falls back when the column does not exist yet", async () => {
    const calls: Array<Record<string, unknown>> = [];
    let first = true;
    const db = {
      from: (table: string) => table === "flow_followup_roles"
        ? { select: () => ({ eq: () => ({ eq: async () => ({ data: [], error: null }) }) }) }
        : {
          select: () => ({ eq: () => ({ eq: () => ({ eq: async () => ({ data: [{ id: "r1", flow_id: "f", lane: "reminder" }], error: null }) }) }) }),
          update: (patch: Record<string, unknown>) => {
            calls.push(patch);
            const result = first && "ended_by_user_id" in patch ? { data: null, error: { code: "42703", message: "no column" } } : { data: [{ id: "r1" }], error: null };
            if (first) first = false;
            return { in: () => ({ eq: () => ({ eq: () => ({ select: async () => result }) }) }) };
          },
        },
    };
    const { stopReminder } = await import("./followup-roles");
    expect(await stopReminder(db as never, "a", "c", "user-1")).toBe(1);
    expect(calls[0]).toMatchObject({ ended_by_user_id: "user-1", end_reason: "reminder_stopped" });
    expect("ended_by_user_id" in calls[1]).toBe(false);
  });
});
