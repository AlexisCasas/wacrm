import { describe, expect, it } from "vitest";
import { assessVoucherReplacement, isVoucherReplacementReason, type VoucherReplacementPreflight } from "./voucher-replacement-policy";

const valid: VoucherReplacementPreflight = {
  logisticsStatus: "ready_for_dispatch", packagingMode: "voucher_direct", currentVoucherId: "synthetic-v1",
  trackingMode: "shalom", trackingState: "requires_attention", logisticStatus: null,
  cancelled: false, finalized: false, manuallyDelivered: false, hasUnresolvedDispatch: false,
};
describe("SHALOM-VR-01 read-only preflight", () => {
  it("lets Logistics replace a processed order that never had packaging", () => {
    expect(assessVoucherReplacement({ ...valid, logisticsStatus: "ready_for_dispatch", packagingMode: "voucher_direct" }))
      .toEqual({ eligible: true, requiresSupervisor: false, reason: "eligible" });
  });

  it("identifies a Shalom correction as requiring a supervisor once dispatched", () => {
    expect(assessVoucherReplacement({ ...valid, packagingMode: "standard" })).toEqual({ eligible: true, requiresSupervisor: true, reason: "eligible" });
  });
  it("allows a logistics-stage correction without relaxing packaging rules", () => {
    expect(assessVoucherReplacement({ ...valid, logisticsStatus: "packing", packagingMode: "standard" }))
      .toEqual({ eligible: true, requiresSupervisor: false, reason: "eligible" });
  });
  it.each([
    [{ trackingMode: "manual" }, "not_shalom"],
    [{ currentVoucherId: null }, "no_current_voucher"],
    [{ cancelled: true }, "cancelled"],
    [{ finalized: true }, "finalized"],
    [{ manuallyDelivered: true }, "manually_delivered"],
    [{ trackingState: "delivered" }, "tracking_closed"],
    [{ trackingState: "stopped" }, "tracking_closed"],
    [{ logisticStatus: "in_transit" }, "shipment_in_destination"],
    [{ logisticStatus: "at_destination" }, "shipment_in_destination"],
    [{ hasUnresolvedDispatch: true }, "message_in_flight"],
    [{ logisticsStatus: "pending_voucher" }, "unsupported_state"],
  ] as const)("refuses unsafe state: %j", (patch, reason) => {
    expect(assessVoucherReplacement({ ...valid, ...patch })).toMatchObject({ eligible: false, reason });
  });
  it("only accepts the agreed reason codes", () => {
    for (const code of ["not_found", "wrong_destination", "customer_change", "other"]) expect(isVoucherReplacementReason(code)).toBe(true);
    for (const code of ["", "none", "payment_change", null, {}]) expect(isVoucherReplacementReason(code)).toBe(false);
  });
});
