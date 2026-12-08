import { NextResponse } from "next/server";

import { toErrorResponse } from "@/lib/auth/account";
import { supabaseAdmin } from "@/lib/flows/admin-client";
import { authorize } from "@/lib/orders/logistics/http";
import { isUuid } from "@/lib/orders/logistics/files";
import { assessVoucherReplacement, type VoucherReplacementPreflight } from "@/lib/orders/logistics/voucher-replacement-policy";

/**
 * SHALOM-VR-01. Read-only eligibility preview. Intentionally no POST, upload,
 * SQL mutation or outbound message. Disabled unless explicitly enabled on a
 * non-production environment. This must NEVER be treated as an authorization
 * for a later write: the future transactional RPC must recheck everything.
 */
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    if (process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW !== "true") {
      return NextResponse.json({ error: "feature_disabled" }, { status: 404 });
    }
    const auth = await authorize();
    if (!auth.ok) return auth.response;
    const { orderId } = await params;
    if (!isUuid(orderId)) return NextResponse.json({ error: "invalid_order_id" }, { status: 400 });
    const db = supabaseAdmin();
    const accountId = auth.ctx.accountId;

    const [order, logistics, mode, shipment, cancellations, finalizations, manualDeliveries, templateDispatches, voucherDispatches] =
      await Promise.all([
        db.from("order_confirmations").select("id").eq("id", orderId).eq("account_id", accountId).maybeSingle(),
        db.from("order_logistics").select("status, packaging_mode, voucher_document_id").eq("order_id", orderId).eq("account_id", accountId).maybeSingle(),
        db.from("order_tracking_modes").select("tracking_mode").eq("order_id", orderId).eq("account_id", accountId).maybeSingle(),
        db.from("order_shipments").select("tracking_state, logistic_status").eq("order_id", orderId).eq("account_id", accountId).maybeSingle(),
        db.from("order_cancellations").select("order_id").eq("order_id", orderId).eq("account_id", accountId).limit(1),
        db.from("order_finalizations").select("order_id").eq("order_id", orderId).eq("account_id", accountId).is("cleared_at", null).limit(1),
        db.from("order_manual_deliveries").select("order_id").eq("order_id", orderId).eq("account_id", accountId).limit(1),
        db.from("order_customer_template_dispatches").select("id").eq("order_id", orderId).eq("account_id", accountId).in("status", ["claimed", "sending", "uncertain"]).limit(1),
        db.from("order_shipment_voucher_messages").select("id").eq("order_id", orderId).eq("account_id", accountId).in("status", ["claimed", "sending", "uncertain"]).limit(1),
      ]);
    const all = [order, logistics, mode, shipment, cancellations, finalizations, manualDeliveries, templateDispatches, voucherDispatches];
    if (all.some((q) => q.error)) {
      console.error("[shalom-vr01] read-only preflight failed");
      return NextResponse.json({ error: "internal_error" }, { status: 500 });
    }
    if (!order.data) return NextResponse.json({ error: "not_found" }, { status: 404 });
    const l = logistics.data as { status: VoucherReplacementPreflight["logisticsStatus"]; packaging_mode: VoucherReplacementPreflight["packagingMode"]; voucher_document_id: string | null } | null;
    const s = shipment.data as { tracking_state: string | null; logistic_status: string | null } | null;
    const m = mode.data as { tracking_mode: string } | null;
    const input: VoucherReplacementPreflight = {
      logisticsStatus: l?.status ?? null,
      packagingMode: l?.packaging_mode ?? null,
      currentVoucherId: l?.voucher_document_id ?? null,
      trackingMode: m?.tracking_mode ?? "shalom",
      trackingState: s?.tracking_state ?? null,
      logisticStatus: s?.logistic_status ?? null,
      cancelled: (cancellations.data?.length ?? 0) > 0,
      finalized: (finalizations.data?.length ?? 0) > 0,
      manuallyDelivered: (manualDeliveries.data?.length ?? 0) > 0,
      hasUnresolvedDispatch: (templateDispatches.data?.length ?? 0) > 0 || (voucherDispatches.data?.length ?? 0) > 0,
    };
    return NextResponse.json(
      { ...assessVoucherReplacement(input), preview_only: true, write_enabled: false },
      { headers: { "Cache-Control": "no-store" } },
    );
  } catch (error) {
    return toErrorResponse(error);
  }
}
