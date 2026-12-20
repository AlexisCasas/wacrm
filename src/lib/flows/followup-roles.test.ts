import { describe, expect, it } from "vitest";
import { pauseRunsForSellerMessage } from "./followup-roles";
import { createMemoryDb } from "./test-support/memory-db";

const run = (id: string, flow_id: string, lane: string, extra: Record<string, unknown> = {}) => ({ id, account_id: "a", contact_id: "c", flow_id, lane, status: "active", ...extra });
const world = (marked: string[]) => createMemoryDb({
  flow_followup_roles: marked.map((flow_id) => ({ account_id: "a", flow_id, role: "payment_reminder" })),
  flow_runs: [run("pay", "payment", "main"), run("follow", "drill", "follow_up")],
});
const status = (db: ReturnType<typeof world>) => db.table("flow_runs").map((r) => r.status);

describe("a seller's message on a lane account", () => {
  it("leaves a marked payment reminder and the product follow-up running", async () => {
    const db = world(["payment"]);
    expect(await pauseRunsForSellerMessage(db.client as never, "a", "c")).toBeNull();
    expect(status(db)).toEqual(["active", "active"]);
  });
  it("stops an unmarked main flow, not the follow-up", async () => {
    const db = world([]);
    await pauseRunsForSellerMessage(db.client as never, "a", "c");
    expect(status(db)).toEqual(["paused_by_agent", "active"]);
  });
  it("recognises the reminder when it runs as a subflow", async () => {
    const db = world(["payment-sub"]);
    db.table("flow_runs")[0].current_flow_id = "payment-sub";
    await pauseRunsForSellerMessage(db.client as never, "a", "c");
    expect(status(db)).toEqual(["active", "active"]);
  });
  it("another account's mark does not count", async () => {
    const db = world([]);
    db.table("flow_followup_roles").push({ account_id: "other", flow_id: "payment", role: "payment_reminder" });
    await pauseRunsForSellerMessage(db.client as never, "a", "c");
    expect(status(db)).toEqual(["paused_by_agent", "active"]);
  });
});
