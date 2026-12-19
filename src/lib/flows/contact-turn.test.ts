import { beforeEach, describe, expect, it, vi } from "vitest";
import { takeContactTurn } from "./contact-turn";

// The degrade rules. Real exclusion between processes is proven in contact-turn.engine.http.test.ts.
const db = (answer: (fn: string) => { data?: unknown; error?: { code: string } }) => {
  const calls: string[] = [];
  return { calls, client: { rpc: async (fn: string) => { calls.push(fn); return answer(fn); } } as never };
};
beforeEach(() => { delete (globalThis as { __flowContactTurns?: unknown }).__flowContactTurns; vi.useRealTimers(); });

describe("contact turn", () => {
  it("without the migration: only the in-process answer counts, and the database is not asked again for a minute", async () => {
    const { calls, client } = db(() => ({ error: { code: "PGRST202" } }));
    const a = await takeContactTurn(client, "a", "c", false);
    expect(a.busy).toBe(false);
    expect(await a.stillMine()).toBe(true);
    await a.release();
    const b = await takeContactTurn(client, "a", "c", true);
    expect(b.busy).toBe(true);
    await b.release();
    expect(calls).toEqual(["flow_turn_acquire"]);
  });
  it("refused by the database: busy", async () => {
    const { client } = db(() => ({ data: false }));
    const t = await takeContactTurn(client, "a", "c", false);
    expect(t.busy).toBe(true);
    await t.release();
  });
  it("nested passes share one holder and release once, at the end", async () => {
    const { calls, client } = db(() => ({ data: true }));
    const outer = await takeContactTurn(client, "a", "c", false);
    const inner = await takeContactTurn(client, "a", "c", false);
    await inner.release();
    expect(calls).not.toContain("flow_turn_release");
    await outer.release();
    await outer.release();
    expect(calls.filter((c) => c === "flow_turn_release")).toHaveLength(1);
  });
  it("a turn somebody else took is reported lost; a database that cannot answer is not", async () => {
    let renew: { data?: unknown; error?: { code: string } } = { data: false };
    const { client } = db((fn) => (fn === "flow_turn_renew" ? renew : { data: true }));
    const t = await takeContactTurn(client, "a", "c", false);
    expect(await t.stillMine()).toBe(false);
    renew = { error: { code: "57014" } };
    expect(await t.stillMine()).toBe(true);
    await t.release();
  });
});
