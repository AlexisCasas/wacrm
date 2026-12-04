import { describe, expect, it } from "vitest";
import { COMMERCIAL_PAYMENT_PENDING_MS, isPaymentPendingActive, paymentPendingExpiry } from "./payment-pending";
describe("commercial payment pending 24h", () => {
  it("expires exactly 24h after send", () => {
    const sent = new Date("2026-12-04T15:30:00.000Z");
    const expiry = paymentPendingExpiry(sent);
    expect(expiry.getTime() - sent.getTime()).toBe(COMMERCIAL_PAYMENT_PENDING_MS);
    expect(isPaymentPendingActive(expiry.toISOString(), expiry.getTime() - 1)).toBe(true);
    expect(isPaymentPendingActive(expiry.toISOString(), expiry.getTime())).toBe(false);
  });
  it("fails closed for invalid timestamps", () => {
    expect(isPaymentPendingActive(undefined, Date.now())).toBe(false);
    expect(isPaymentPendingActive("invalid", Date.now())).toBe(false);
  });
});
