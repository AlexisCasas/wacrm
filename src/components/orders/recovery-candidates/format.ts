import type { CandidateStatus } from "@/lib/orders/recovery-candidates/types";

// Display helpers of the recovery-candidates inbox. The three states read differently (colour AND label).
export const REVIEW_TONE: Record<CandidateStatus, string> = {
  identified: "bg-amber-500/15 text-amber-700 dark:text-amber-300",
  dismissed: "bg-slate-500/15 text-slate-700 dark:text-slate-300",
  superseded: "bg-sky-500/15 text-sky-700 dark:text-sky-300",
};

export const isIn = <T extends string>(list: readonly T[], value: string | null | undefined): value is T => typeof value === "string" && (list as readonly string[]).includes(value);

export const LOGISTICS_STATES = ["pending_voucher", "voucher_validated", "packing", "ready_for_dispatch"] as const;
export const SHIPMENT_STATES = ["registered", "at_origin", "in_transit", "at_destination", "delivered"] as const;
export const TRACKING_STATES = ["active", "requires_attention", "stopped", "delivered"] as const;
export const PICKUP_STATES = ["none", "waiting_pickup", "alerted_15d", "abandoned", "completed"] as const;
export const SITUATIONS = ["voucher", "packed", "in_transit", "at_destination"] as const;
export const ROLES = ["logistics", "supervisor", "commercial", "none"] as const;
