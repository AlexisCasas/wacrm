import { describe, expect, it } from "vitest";
import { followUpConfig, sameProduct } from "./lanes-behaviour";
import { createMemoryDb } from "./test-support/memory-db";

describe("who has lanes", () => {
  const row = { account_id: "a", mode: "on", product_field_id: "p", destination_field_id: "d" };
  const config = (rows: Record<string, unknown>[]) => followUpConfig(createMemoryDb({ account_flow_followup_settings: rows }).client as never, "a");
  it("no row, off, or incomplete settings: none", async () => {
    expect(await config([])).toBeNull();
    expect(await config([{ ...row, mode: "off" }])).toBeNull();
    expect(await config([{ ...row, destination_field_id: null }])).toBeNull();
    expect(await config([{ ...row, account_id: "other" }])).toBeNull();
  });
  it("on and draining", async () => {
    expect(await config([row])).toEqual({ mode: "on", productFieldId: "p", destinationFieldId: "d" });
    expect(await config([{ ...row, mode: "draining" }])).toMatchObject({ mode: "draining" });
  });
  it("a templated value identifies no product", () => {
    const nodes = [{ node_type: "set_contact_field", config: { field: "custom:p", value: "{{vars.x}}" } }];
    expect(sameProduct({ flowId: "1", nodes }, { flowId: "2", nodes }, "p")).toBe(false);
  });
});
