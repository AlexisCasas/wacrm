/**
 * SHALOM-VR-01: conservative preflight policy for a future supervised
 * voucher replacement. PURE: never mutates orders, shipments, payments or messages.
 * A positive result is not authorization to write. Database-side validation is
 * mandatory when the replacement transaction is implemented.
 */
export type VoucherReplacementReason = "not_found" | "wrong_destination" | "customer_change" | "other";

export type VoucherReplacementPreflight = {
  logisticsStatus: "pending_voucher" | "voucher_validated" | "packing" | "ready_for_dispatch" | null;
  packagingMode: "standard" | "voucher_direct" | null;
  currentVoucherId: string | null;
  trackingMode: "shalom" | "manual" | string | null;
  trackingState: string | null;
  logisticStatus: string | null;
  cancelled: boolean;
  finalized: boolean;
  manuallyDelivered: boolean;
  hasUnresolvedDispatch: boolean;
};

export type VoucherReplacementDecision =
  | { eligible: true; requiresSupervisor: boolean; reason: "eligible" }
  | { eligible: false; requiresSupervisor: false; reason:
      | "not_shalom" | "no_current_voucher" | "cancelled" | "finalized"
      | "manually_delivered" | "tracking_closed" | "shipment_in_destination"
      | "message_in_flight" | "unsupported_state" };

export function assessVoucherReplacement(p: VoucherReplacementPreflight): VoucherReplacementDecision {
  const deny = (reason: Exclude<VoucherReplacementDecision, { eligible: true }>["reason"]): VoucherReplacementDecision =>
    ({ eligible: false, requiresSupervisor: false, reason });
  if (p.trackingMode !== "shalom") return deny("not_shalom");
  if (p.cancelled) return deny("cancelled");
  if (p.finalized) return deny("finalized");
  if (p.manuallyDelivered) return deny("manually_delivered");
  if (!p.currentVoucherId) return deny("no_current_voucher");
  if (p.trackingState === "delivered" || p.trackingState === "stopped" || p.logisticStatus === "delivered") return deny("tracking_closed");
  if (p.logisticStatus === "at_destination" || p.logisticStatus === "in_transit") return deny("shipment_in_destination");
  if (p.hasUnresolvedDispatch) return deny("message_in_flight");
  if (!["voucher_validated", "packing", "ready_for_dispatch"].includes(p.logisticsStatus ?? "")) return deny("unsupported_state");
  return { eligible: true, requiresSupervisor: p.logisticsStatus === "ready_for_dispatch" && p.packagingMode !== "voucher_direct", reason: "eligible" };
}

export function isVoucherReplacementReason(value: unknown): value is VoucherReplacementReason {
  return value === "not_found" || value === "wrong_destination" || value === "customer_change" || value === "other";
}
