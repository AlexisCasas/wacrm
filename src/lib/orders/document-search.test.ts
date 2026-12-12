import { describe, expect, it } from "vitest";
import { normalizeOrderDocumentSearch } from "./document-search";

describe("order document lookup", () => {
  it.each(["12345678", "001234567", "1234567890", "123456789012"])("preserves %s", value => {
    expect(normalizeOrderDocumentSearch(value)).toBe(value);
  });
  it("trims external whitespace only", () => {
    expect(normalizeOrderDocumentSearch(" 001234567 ")).toBe("001234567");
  });
  it.each(["", "   ", "12 34", "123X", "%123", null, 12345678])("rejects %s", value => {
    expect(normalizeOrderDocumentSearch(value)).toBeNull();
  });
});
