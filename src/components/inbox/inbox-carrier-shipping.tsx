"use client";

import { useEffect, useState } from "react";
import { Loader2 } from "lucide-react";
import { ShalomSection } from "@/components/orders/shalom/shalom-section";
import { ManualCarrierDocumentsPreview } from "@/components/orders/logistics/manual-carrier-documents-preview";
import { ManualPackagingQa } from "@/components/orders/logistics/manual-packaging-qa";
import { ManualStatusQa } from "@/components/orders/logistics/manual-status-qa";
import { api, LOGISTICS_CHANGED_EVENT } from "@/components/orders/logistics/api";
import { resolveCarrierUiGate, type CarrierUiGate } from "@/lib/orders/manual-carrier-ui-gate";

// Only the Logistics/Supervisor logistics Inbox mounts this component.
// No network request or UI change when the feature preview is OFF.
const PREVIEW = process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED === "true" ||
  process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true";

export function InboxCarrierShipping({ orderId }: { orderId: string }) {
  const [gate, setGate] = useState<CarrierUiGate>({ kind: "blocked", agencyName: null });
  const [loading, setLoading] = useState(PREVIEW);
  useEffect(() => {
    if (!PREVIEW) return;
    let active = true;
    let sequence = 0;
    const refresh = async () => {
      const current = ++sequence;
      setLoading(true);
      const response = await api<{ tracking_mode: unknown; manual_agency_name: unknown }>(
        `/api/orders/logistics/orders/${orderId}/tracking-mode`,
      );
      if (!active || current !== sequence) return;
      setGate(resolveCarrierUiGate(response.ok, response.body));
      setLoading(false);
    };
    const changed = (event: Event) => {
      if ((event as CustomEvent<{ orderId?: string }>).detail?.orderId === orderId) void refresh();
    };
    void refresh();
    window.addEventListener(LOGISTICS_CHANGED_EVENT, changed);
    return () => {
      active = false;
      window.removeEventListener(LOGISTICS_CHANGED_EVENT, changed);
    };
  }, [orderId]);

  // Preserve the existing Inbox exactly, including Shalom's original title.
  if (!PREVIEW || (!loading && gate.kind === "shalom")) return (
    <section className="space-y-3">
      <div>
        <p className="text-sm font-semibold">Envío · Shalom</p>
        <p className="mt-0.5 text-xs text-muted-foreground">
          Orden, código y seguimiento del despacho.
        </p>
      </div>
      <ShalomSection orderId={orderId} />
    </section>
  );

  // Never silently display Shalom on a manual order, or when mode cannot be read.
  if (loading || gate.kind === "blocked") return (
    <section className="space-y-2" role="status">
      <p className="text-sm font-semibold">Envío</p>
      <p className="flex items-center gap-2 text-xs text-muted-foreground">
        {loading ? <><Loader2 className="size-3.5 animate-spin" /> Consultando agencia…</> :
          "No se pudo verificar la agencia. Seguimiento bloqueado."}
      </p>
    </section>
  );

  return (
    <section className="space-y-3" aria-label="Envío de otra agencia">
      <div>
        <p className="text-sm font-semibold">Envío · {gate.agencyName}</p>
        <p className="mt-0.5 text-xs text-muted-foreground">
          Seguimiento manual · No utiliza la guía ni el rastreo de Shalom.
        </p>
      </div>
      <ManualCarrierDocumentsPreview orderId={orderId} />
      <ManualPackagingQa orderId={orderId} />
      <ManualStatusQa orderId={orderId} />
    </section>
  );
}
