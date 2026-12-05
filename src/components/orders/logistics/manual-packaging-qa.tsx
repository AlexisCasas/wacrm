"use client";

import { packagingStartMessage, packagingStartRejected } from "@/lib/orders/manual-carrier-error-messages";
import { useEffect, useRef, useState } from "react";
import { Loader2, PackageCheck } from "lucide-react";
import { Button } from "@/components/ui/button"
import { isManualPackagingQaVisible } from "@/lib/orders/manual-qa-visibility";
import { api, LOGISTICS_CHANGED_EVENT, newRequestKey, notifyLogisticsChanged } from "@/components/orders/logistics/api";

// Separate manual-only QA controls. Never rendered for Shalom or with preview off.
// Both corresponding server endpoints must be independently enabled on isolated QA.

type Receipt = { id: string; original_filename: string };
type Evidence = { id: string; original_filename: string; created_at?: string };
type Phase = "loading" | "ready" | "packing" | "processed" | "blocked";

export function ManualPackagingQa({ orderId }: { orderId: string }) {
  const qaPackaging = isManualPackagingQaVisible();
  const sendEnabled = (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED === "true" &&
    process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_SEND_ENABLED === "true") ||
    (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
     process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING === "true");
  const [documents, setDocuments] = useState<Receipt[]>([]);
  const [receiptId, setReceiptId] = useState("");
  const [phase, setPhase] = useState<Phase>("loading");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [evidence, setEvidence] = useState<Evidence[]>([]);
  const sendKeyRef = useRef(newRequestKey());
  const uploadKeyRef = useRef(newRequestKey());
  const [previewUrl, setPreviewUrl] = useState<{ id: string; url: string } | null>(null);
  const selected = evidence[0];

  useEffect(() => {
    if (!qaPackaging) return;
    let cancelled = false;
    let reading = false;
    const load = async () => {
      if (reading) return;
      reading = true;
      const [receipts, state] = await Promise.all([
        api<{ documents: Receipt[] }>(
          `/api/orders/logistics/orders/${orderId}/manual-carrier-documents`,
        ),
        api<{ status: string }>(
          `/api/orders/logistics/orders/${orderId}/manual-status`,
        ),
      ]);
      reading = false;
      if (cancelled) return;
      if (!receipts.ok || !Array.isArray(receipts.body.documents) || !state.ok ||
          !["pending", "packing", "processed", "in_transit", "at_destination", "finalized"].includes(state.body.status)) {
        setError("No se pudieron verificar boletas y estado. Acciones bloqueadas.");
        setPhase("blocked");
        return;
      }
      if (state.body.status === "packing") {
        const photos = await api<{ evidence: Evidence[] }>(
          `/api/orders/logistics/orders/${orderId}/manual-packaging/evidence`,
        );
        if (cancelled) return;
        setEvidence(photos.ok && Array.isArray(photos.body.evidence) ? photos.body.evidence : []);
      }
      setDocuments(receipts.body.documents);
      setReceiptId((previous) => receipts.body.documents.some((doc) => doc.id === previous) ? previous : "");
      setError("");
      setPhase(state.body.status === "packing" ? "packing" :
        ["processed", "in_transit", "at_destination", "finalized"].includes(state.body.status) ? "processed" : "ready");
    };
    const changed = (event: Event) => {
      if ((event as CustomEvent<{ orderId?: string }>).detail?.orderId === orderId) void load();
    };
    window.addEventListener(LOGISTICS_CHANGED_EVENT, changed);
    void load();
    return () => {
      cancelled = true;
      window.removeEventListener(LOGISTICS_CHANGED_EVENT, changed);
    };
  }, [orderId, qaPackaging]);

  useEffect(() => {
    if (!selected) return;
    let cancelled = false;
    void api<{ url?: string }>(`/api/orders/logistics/orders/${orderId}/manual-packaging/evidence/${selected.id}/url`)
      .then((r) => { if (!cancelled && r.ok && r.body.url) setPreviewUrl({ id: selected.id, url: r.body.url }); });
    return () => { cancelled = true; };
  }, [orderId, selected]);

  const start = async () => {
    if (phase !== "ready" || !receiptId || busy) return;
    if (!window.confirm("¿Iniciar embalaje manual usando esta boleta de transporte? No valida el pago.")) return;
    setBusy(true);
    setError("");
    const response = await api<{ status: string }>(
      `/api/orders/logistics/orders/${orderId}/manual-packaging/start`,
      { method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ receipt_document_id: receiptId }) },
    );
    setBusy(false);
    if (!response.ok && packagingStartRejected(response)) {
      // Definite rejection: the order was not changed; keep the form usable.
      setError(packagingStartMessage(response));
      return;
    }
    if (!response.ok || response.body.status !== "packing") {
      setError(packagingStartMessage(response));
      setPhase("blocked");
      return;
    }
    setPhase("packing");
    notifyLogisticsChanged(orderId);
  };

  const uploadPhoto = async (file: File | undefined) => {
    if (!file || phase !== "packing" || busy) return;
    setBusy(true);
    setError("");
    const form = new FormData();
    form.append("file", file);
    form.append("request_key", uploadKeyRef.current);
    const response = await api<{ evidence: Evidence }>(
      `/api/orders/logistics/orders/${orderId}/manual-packaging/evidence`,
      { method: "POST", body: form },
    );
    setBusy(false);
    if (!response.ok) {
      setError("No se pudo guardar la foto (solo JPG o PNG). Inténtalo de nuevo.");
      // A rejected key may be bound to different content: use a fresh one next time.
      uploadKeyRef.current = newRequestKey();
      return;
    }
    uploadKeyRef.current = newRequestKey();
    notifyLogisticsChanged(orderId);
  };

  const send = async () => {
    if (!sendEnabled || phase !== "packing" || busy || !selected) return;
    if (!window.confirm(`¿Enviar la plantilla de embalaje al cliente con la foto "${selected.original_filename}"? Solo un envío confirmado pasará el pedido a Procesado.`)) return;
    setBusy(true);
    setError("");
    const response = await api<{ status: string; order_status: string; dispatch_id: string }>(
      `/api/orders/logistics/orders/${orderId}/manual-packaging/send`,
      { method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ request_key: sendKeyRef.current, evidence_id: selected.id }) },
    );
    setBusy(false);
    if (!response.ok || response.body.status !== "sent" ||
        response.body.order_status !== "processed" || !response.body.dispatch_id) {
      // Never resend automatically: Meta may have accepted the first message.
      setPhase("blocked");
      setError("Envío no confirmado. Revisa el registro de envíos antes de continuar; no se reintentará automáticamente.");
      return;
    }
    setPhase("processed");
    notifyLogisticsChanged(orderId);
  };

  if (!qaPackaging) return null;
  return (
    <section className="space-y-3 rounded-lg border border-border p-3"
      aria-label="Embalaje de otras agencias">
      <h5 className="flex items-center gap-2 text-xs font-semibold">
        <PackageCheck className="size-4" />Embalaje manual
      </h5>
      <p className="text-[11px] text-muted-foreground">
        Solo Otras agencias. La boleta logística permite iniciar el embalaje sin validar el pago.
      </p>
      {phase === "loading" && <p role="status" className="flex items-center gap-2 text-xs">
        <Loader2 className="size-3 animate-spin" />Consultando boletas…
      </p>}
      {phase === "ready" && <>
        <label htmlFor={`manual-packing-receipt-${orderId}`} className="block text-xs">Boleta logística</label>
        <select id={`manual-packing-receipt-${orderId}`} value={receiptId}
          disabled={busy} onChange={(e) => setReceiptId(e.target.value)}
          className="h-9 w-full rounded border border-input bg-background px-2 text-xs">
          <option value="">Selecciona una boleta registrada</option>
          {documents.map((doc) => <option key={doc.id} value={doc.id}>{doc.original_filename}</option>)}
        </select>
        <Button type="button" variant="outline" size="sm" disabled={!receiptId || busy}
          onClick={() => void start()}>Iniciar embalaje manual</Button>
      </>}
      {phase === "packing" && <>
        <label htmlFor={`manual-packing-photo-${orderId}`} className="block text-xs">
          Foto del paquete embalado (JPG o PNG)
        </label>
        <input id={`manual-packing-photo-${orderId}`} type="file" accept="image/jpeg,image/png"
          capture="environment" disabled={busy} className="block w-full text-xs"
          onChange={(e) => { void uploadPhoto(e.target.files?.[0]); e.target.value = ""; }} />
        {selected ? <div className="space-y-1" data-testid="selected-photo">
          <p className="text-[11px] text-muted-foreground">
            {`Se enviará esta foto (la más reciente${evidence.length > 1 ? `, de ${evidence.length} subidas` : ""}): ${selected.original_filename}`}
            {selected.created_at ? ` · ${new Date(selected.created_at).toLocaleString("es-PE")}` : ""}
          </p>
          {previewUrl?.id === selected.id && (
            // eslint-disable-next-line @next/next/no-img-element
            <img src={previewUrl.url} alt="Foto del paquete embalado que se enviará" className="max-h-40 rounded border border-border" />
          )}
        </div> : <p className="text-[11px] text-muted-foreground">Falta la foto del paquete.</p>}
      </>}
      {phase === "packing" && sendEnabled && <Button type="button" variant="outline" size="sm"
        disabled={busy || !selected} onClick={() => void send()}>
        {busy ? "Procesando…" : "Enviar plantilla de embalaje"}
      </Button>}
      {phase === "processed" && <p role="status" className="text-xs">
        Envío confirmado: pedido Procesado. El seguimiento posterior es manual.
      </p>}
      {error && <p role="alert" className="text-xs text-destructive">{error}</p>}
    </section>
  );
}
