// @vitest-environment node
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { createWorld, QA_ENABLED, type QaWorld } from "@/lib/orders/logistics/test-support/qa-env";
import { INBOX_CONVERSATION_SELECT } from "./conversations";
import { planInboxSearch } from "./search-query";
import type { SupabaseClient } from "@supabase/supabase-js";

let w: QaWorld;
const ids: Record<string,string> = {};
vi.setConfig({ testTimeout: 30000, hookTimeout: 120000 });
describe.skipIf(!QA_ENABLED)("INBOX-STAB-02B3 authenticated PostgREST equivalence", () => {
  beforeAll(async () => {
    w = await createWorld();
    let i = 0;
    for (const [key, name, blocked, foreign] of [
      ["commercial", "Ñandú 50%_off", false, false],
      ["logistics", "Ñandú 50%_off", false, false],
      ["shared", "Ñandú 50%_off", false, false],
      ["blocked", "Ñandú 50%_off", true, false],
      ["foreign", "Ñandú 50%_off", false, true],
      ["unmatched", "Otro", false, false],
    ] as const) {
      const account = foreign ? w.accForeign : w.acc;
      const user = foreign ? w.foreign.id : w.owner.id;
      const c = await w.admin.from("contacts").insert({ account_id: account, user_id: user, phone: "5198000000" + (++i), name, blocked }).select("id").single();
      if (c.error) throw c.error;
      const v = await w.admin.from("conversations").insert({ account_id: account, user_id: user, contact_id: c.data.id, last_message_text: "mensaje sintético", last_message_at: "2026-12-01T00:00:00Z" }).select("id").single();
      if (v.error) throw v.error;
      ids[key] = v.data.id;
      if (key === "logistics" || key === "shared") {
        const r = await w.admin.from("conversation_routing").upsert({ conversation_id: v.data.id, account_id: account, stage: key });
        if (r.error) throw r.error;
      }
    }
  });
  afterAll(async () => { if (w) await w.dispose(); });
  async function search(client: SupabaseClient, account: string, term: string, scoped: boolean) {
    const q = client.from("conversations").select(INBOX_CONVERSATION_SELECT).eq("contact.blocked", false).eq("account_id", account);
    if (scoped) q.eq("contact.account_id", account);
    const r = await q.or(planInboxSearch(term).contactOrFilter, { referencedTable: "contact" }).order("last_message_at", {ascending:false}).order("id",{ascending:true}).range(0,999);
    expect(r.error, JSON.stringify(r.error)).toBeNull();
    return r.data ?? [];
  }
  it("preserves actual REST payload, role visibility, blocked exclusion and tenant isolation", async () => {
    for (const [actor, expected] of [[w.comm, ["commercial","shared"]], [w.logi, ["logistics","shared"]], [w.sup, ["commercial","logistics","shared"]], [w.foreign, []]] as const) {
      for (const term of ["Ñandú","50%_off","8000000","ZZZ-no-match"]) {
        const before = await search(actor.client,w.acc,term,false);
        const after = await search(actor.client,w.acc,term,true);
        expect(after).toEqual(before);
        if (term === "Ñandú" || term === "50%_off") expect(after.map(x=>x.id).sort()).toEqual(expected.map(k=>ids[k]).sort());
        expect(after.some(x=>x.id===ids.blocked||x.id===ids.foreign)).toBe(false);
      }
    }
    expect((await search(w.foreign.client,w.accForeign,"Ñandú",true)).map(x=>x.id)).toEqual([ids.foreign]);
  });
});
