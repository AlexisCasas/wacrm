"use client";

import { useEffect, useState } from "react";
import { Loader2 } from "lucide-react";

import { LogisticsPanel } from "@/components/orders/logistics/logistics-panel";
import { ManualCarrierDocumentsPreview } from "@/components/orders/logistics/manual-carrier-documents-preview";
import { ManualPackagingQa } from "@/components/orders/logistics/manual-packaging-qa";
import { ManualStatusQa } from "@/components/orders/logistics/manual-status-qa";
import { ManualTrackingSelector } from "@/components/orders/logistics/manual-tracking-selector";
import { api, LOGISTICS_CHANGED_EVENT } from "@/components/orders/logistics/api";
import { ShalomSection } from "@/components/orders/shalom/shalom-section";
import { PaymentsSection } from "@/components/orders/payments/payments-section";
import { resolveCarrierUiGate, type CarrierUiGate } from "@/lib/orders/manual-carrier-ui-gate";

// Preview isolation only. Flag OFF renders the same three existing sections
// in the same order, without a new API request and without altering Shalom.
const PREVIEW = process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true";
const QA_SELECTOR = PREVIEW && process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_SELECTOR === "true";

export function CarrierOrderSections({ orderId }: { orderId: string }) {
  const [mode, setMode] = useState<CarrierUiGate>({ kind: "blocked", agencyName: null });
  const [loading, setLoading] = useState(PREVIEW);

  useEffect(() => {
    if (!PREVIEW) return;
    let active = true;
    const read = async () => {
      try {
        const result = await api<{ tracking_mode: unknown; manual_agency_name: unknown }>(
          `/api/orders/logistics/orders/${orderId}/tracking-mode`,
        );
        if (!active) return;
        setMode(resolveCarrierUiGate(result.ok, result.body));
      } catch {
        if (active) setMode({ kind: "blocked", agencyName: null });
      } finally {
        if (active) setLoading(false);
      }
    };
    void read();
    return () => { active = false; };
  }, [orderId]);

  // Recheck the manual-vs-Shalom gate after an explicitly saved modality change.
  // A missing/invalid response blocks logistics instead of exposing Shalom actions.
  useEffect(() => {
    if (!PREVIEW) return;
    let active = true;
    const onChanged = (event: Event) => {
      const detail = (event as CustomEvent<{ orderId?: string }>).detail;
      if (detail?.orderId !== orderId) return;
      setLoading(true);
      void (async () => {
        const result = await api<{ tracking_mode: unknown; manual_agency_name: unknown }>(
          `/api/orders/logistics/orders/${orderId}/tracking-mode`,
        );
        if (!active) return;
        setMode(resolveCarrierUiGate(result.ok, result.body));
        setLoading(false);
      })();
    };
    window.addEventListener(LOGISTICS_CHANGED_EVENT, onChanged);
    return () => { active = false; window.removeEventListener(LOGISTICS_CHANGED_EVENT, onChanged); };
  }, [orderId]);

  // IMPORTANT: exact legacy children and ordering when preview is disabled.
  if (!PREVIEW) return (
    <>
      <LogisticsPanel key={orderId} orderId={orderId} />
      <ShalomSection key={`shalom-${orderId}`} orderId={orderId} />
      <PaymentsSection key={`payments-${orderId}`} orderId={orderId} />
    </>
  );

  if (loading) return (
    <>
      <p className="flex items-center gap-2 text-xs text-muted-foreground" role="status">
        <Loader2 className="size-3.5 animate-spin" /> Comprobando tipo de seguimiento…
      </p>
      <PaymentsSection key={`payments-${orderId}`} orderId={orderId} />
    </>
  );

  if (mode.kind === "blocked") return (
    <>
      <p role="alert" className="text-xs text-destructive">
        No se pudo verificar la modalidad de seguimiento. Acciones logísticas bloqueadas.
      </p>
      <PaymentsSection key={`payments-${orderId}`} orderId={orderId} />
    </>
  );

  if (mode.kind === "manual") return (
    <>
      <section className="space-y-4" aria-label="Logística de otras agencias">
        <ManualTrackingSelector orderId={orderId} allowWrite={QA_SELECTOR} />
        <ManualCarrierDocumentsPreview orderId={orderId} />
        <ManualPackagingQa orderId={orderId} />
        <ManualStatusQa orderId={orderId} />
      </section>
      <PaymentsSection key={`payments-${orderId}`} orderId={orderId} />
    </>
  );

  // A verified Shalom order retains its existing modules intact. In the
  // explicitly authorized QA selector preview, offer the entry point to
  // switch to another carrier *before* packaging begins. Preview OFF
  // still renders the exact legacy sections with no new control.
  return (
    <>
      {QA_SELECTOR && <ManualTrackingSelector orderId={orderId} allowWrite />}
      <LogisticsPanel key={orderId} orderId={orderId} />
      <ShalomSection key={`shalom-${orderId}`} orderId={orderId} />
      <PaymentsSection key={`payments-${orderId}`} orderId={orderId} />
    </>
  );
}
