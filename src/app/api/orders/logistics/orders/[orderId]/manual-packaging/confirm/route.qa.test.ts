// QA only (PR #301): behaviour of the confirm route with auth and database mocked.
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({ authorize: vi.fn(), rpc: vi.fn() }));
vi.mock("@/lib/orders/logistics/http", async (original) => ({ ...(await original<object>()), authorize: mocks.authorize }));
vi.mock("@/lib/flows/admin-client", () => ({ supabaseAdmin: () => ({ rpc: mocks.rpc }) }));
vi.mock("@/lib/whatsapp/meta-api", () => { throw new Error("the confirm route must never load the Meta client"); });
import { POST } from "./route";

const orderId = "11111111-1111-4111-8111-111111111111";
const evidence = "22222222-2222-4222-8222-222222222222";
const flags = ["WACRM_MANUAL_CARRIER_WRITE_ENABLED", "WACRM_MANUAL_CARRIER_PACKAGING_ENABLED", "WACRM_MANUAL_CARRIER_CONFIRM_ENABLED"];
let n = 0;
const call = (body: unknown, id = orderId) =>
  POST(new Request("http://qa/confirm", { method: "POST", body: JSON.stringify(body) }), { params: Promise.resolve({ orderId: id }) });
const valid = { request_key: "qa-request-key-000001", evidence_id: evidence };

beforeEach(() => {
  for (const f of flags) vi.stubEnv(f, "true");
  mocks.authorize.mockResolvedValue({ ok: true, ctx: { accountId: "acc", userId: `user-${n++}` } });
  mocks.rpc.mockResolvedValue({ data: { ok: true, confirmation_id: "c1", replay: false }, error: null });
});
afterEach(() => { vi.unstubAllEnvs(); mocks.rpc.mockReset(); });

describe("manual packaging confirm route", () => {
  it.each(flags)("is disabled without %s", async (flag) => {
    vi.stubEnv(flag, "false");
    expect((await call(valid)).status).toBe(403);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });
  it("returns the authorization refusal untouched", async () => {
    mocks.authorize.mockResolvedValue({ ok: false, response: new Response(null, { status: 401 }) });
    expect((await call(valid)).status).toBe(401);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });
  it("requires a photo and a request key", async () => {
    expect((await call({ request_key: valid.request_key })).status).toBe(400);
    expect((await call({ evidence_id: evidence })).status).toBe(400);
    expect((await call(valid, "x")).status).toBe(400);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });
  it("calls only the internal RPC, with account and actor from the session", async () => {
    const res = await call({ ...valid, account_id: "forged", actor: "forged" });
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ order_status: "processed" });
    expect(mocks.rpc).toHaveBeenCalledTimes(1);
    expect(mocks.rpc.mock.calls[0][0]).toBe("confirm_manual_carrier_packaging");
    expect(mocks.rpc.mock.calls[0][1]).toMatchObject({ p_account: "acc", p_evidence: evidence });
  });
  it.each([
    [{ data: null, error: { code: "42501" } }, 404],
    [{ data: null, error: { code: "57014" } }, 503],
    [{ data: { ok: false, reason: "not_packing" }, error: null }, 409],
  ])("maps database outcome %#", async (outcome, status) => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    mocks.rpc.mockResolvedValue(outcome);
    expect((await call(valid)).status).toBe(status);
  });
});
