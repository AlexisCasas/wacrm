"use client";

import { receiptSendMessage, receiptSendNothingSent } from "@/lib/orders/manual-carrier-error-messages";
import { useEffect, useRef, useState } from "react";
import { FileText, Loader2, Truck } from "lucide-react";
import { Button } from "@/components/ui/button";
import { api, newRequestKey, notifyLogisticsChanged } from "@/components/orders/logistics/api";

// Dedicated read-only panel for manually tracked agencies. No Shalom API,
// payment mutations, document upload, WhatsApp actions or external links
// are triggered automatically. NOT mounted until local QA validates the flow.
type Mode = { tracking_mode: "shalom" | "manual"; manual_agency_name: string | null };
type Document = { id: string; original_filename: string; mime_type: string; created_at: string };
const QA_UPLOAD = (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED === "true" &&
  process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED === "true") ||
  (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
   process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_UPLOAD === "true");
const QA_SEND = (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED === "true" &&
  process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED === "true") ||
  (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
   process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_SEND === "true");
const MAX_SIZE = 8 * 1024 * 1024;
const ALLOWED_TYPES = new Set(["application/pdf", "image/jpeg", "image/png", "image/webp"]);
type View =
  | { state: "loading" }
  | { state: "hidden" }
  | { state: "error"; reason: string }
  | { state: "manual"; agency: string; documents: Document[] };

export function ManualCarrierDocumentsPreview({ orderId }: { orderId: string }) {
  const [view, setView] = useState<View>({ state: "loading" });
  const [openingId, setOpeningId] = useState<string | null>(null);
  const [documentLink, setDocumentLink] = useState<{ id: string; url: string } | null>(null);
  const [openError, setOpenError] = useState("");
  const [uploadFile, setUploadFile] = useState<File | null>(null);
  const [uploadBusy, setUploadBusy] = useState(false);
  const [uploadError, setUploadError] = useState("");
  const [sendingId, setSendingId] = useState<string | null>(null);
  const [sendError, setSendError] = useState("");
  const [sentDocumentIds, setSentDocumentIds] = useState<string[]>([]);
  const [blockedSendIds, setBlockedSendIds] = useState<string[]>([]);
  const sendKeysRef = useRef<Record<string, string>>({});
  const requestKeyRef = useRef(newRequestKey());
  const selectedRef = useRef<HTMLInputElement>(null);
  useEffect(() => {
    let cancelled = false;
    const run = async () => {
      const mode = await api<Mode>(`/api/orders/logistics/orders/${orderId}/tracking-mode`);
      if (cancelled) return;
      if ([401, 403, 404].includes(mode.status)) { setView({ state: "hidden" }); return; }
      if (!mode.ok) { setView({ state: "error", reason: "No se pudo consultar el seguimiento." }); return; }
      if (mode.body.tracking_mode === "shalom") { setView({ state: "hidden" }); return; }
      if (mode.body.tracking_mode !== "manual" || !mode.body.manual_agency_name?.trim()) {
        setView({ state: "error", reason: "Modalidad de seguimiento inválida." });
        return;
      }
      const docs = await api<{ documents: Document[] }>(
        `/api/orders/logistics/orders/${orderId}/manual-carrier-documents`,
      );
      if (cancelled) return;
      if (!docs.ok || !Array.isArray(docs.body.documents)) {
        setView({ state: "error", reason: "No se pudieron consultar las boletas logísticas." });
        return;
      }
      setView({ state: "manual", agency: mode.body.manual_agency_name, documents: docs.body.documents });
    };
    void run();
    return () => { cancelled = true; };
  }, [orderId]);

  const prepareDocument = async (documentId: string) => {
    if (openingId !== null) return;
    setOpeningId(documentId);
    setOpenError("");
    setDocumentLink(null);
    const result = await api<{ url: string; expires_in: number }>(
      `/api/orders/logistics/orders/${orderId}/manual-carrier-documents/${documentId}/url`,
    );
    setOpeningId(null);
    if (!result.ok || typeof result.body.url !== "string") {
      setOpenError("No se pudo obtener la boleta. Inténtalo nuevamente.");
      return;
    }
    try {
      const parsed = new URL(result.body.url, window.location.origin);
      const localHttp = parsed.protocol === "http:" && ["localhost", "127.0.0.1"].includes(parsed.hostname);
      if (parsed.protocol !== "https:" && !localHttp) throw new Error("unsafe_url");
      setDocumentLink({ id: documentId, url: parsed.href });
    } catch {
      setOpenError("El enlace recibido no es válido.");
    }
  };

  const upload = async () => {
    if (!QA_UPLOAD || !uploadFile || uploadBusy || view.state !== "manual") return;
    if (uploadFile.size === 0 || uploadFile.size > MAX_SIZE || !ALLOWED_TYPES.has(uploadFile.type)) {
      setUploadError("Selecciona una imagen o PDF de hasta 8 MB.");
      return;
    }
    setUploadBusy(true);
    setUploadError("");
    const form = new FormData();
    form.set("file", uploadFile);
    form.set("request_key", requestKeyRef.current);
    const result = await api<{ document: Document }>(
      `/api/orders/logistics/orders/${orderId}/manual-carrier-documents`,
      { method: "POST", body: form },
    );
    setUploadBusy(false);
    if (!result.ok || !result.body.document?.id) {
      setUploadError("No se pudo registrar la boleta. Puedes reintentar con el mismo archivo.");
      return;
    }
    setView((prior) => prior.state === "manual" ? {
      ...prior, documents: [result.body.document, ...prior.documents.filter((d) => d.id !== result.body.document.id)],
    } : prior);
    setUploadFile(null);
    if (selectedRef.current) selectedRef.current.value = "";
    requestKeyRef.current = newRequestKey();
    notifyLogisticsChanged(orderId);
  };

  const sendReceipt = async (documentId: string) => {
    if (!QA_SEND || view.state !== "manual" || sendingId !== null ||
        sentDocumentIds.includes(documentId) || blockedSendIds.includes(documentId)) return;
    if (!window.confirm("¿Enviar esta boleta logística al cliente por WhatsApp? No valida el pago.")) return;
    const key = sendKeysRef.current[documentId] ?? newRequestKey();
    sendKeysRef.current[documentId] = key;
    setSendingId(documentId);
    setSendError("");
    const result = await api<{ status: string; dispatch_id: string }>(
      `/api/orders/logistics/orders/${orderId}/manual-carrier-documents/${documentId}/send`,
      { method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ request_key: key }) },
    );
    setSendingId(null);
    if (!result.ok) {
      // Block retries only when the response cannot prove that nothing was
      // sent. A definite pre-dispatch rejection (disabled, forbidden, invalid)
      // leaves the ledger untouched and the operator may retry.
      if (!receiptSendNothingSent(result)) {
        setBlockedSendIds((previous) => [...new Set([...previous, documentId])]);
      }
      setSendError(receiptSendMessage(result));
      return;
    }
    if (result.body.status !== "sent" || typeof result.body.dispatch_id !== "string") {
      setBlockedSendIds((previous) => [...new Set([...previous, documentId])]);
      setSendError("Respuesta de envío no verificable. Revisa el historial antes de continuar.");
      return;
    }
    setSentDocumentIds((previous) => [...new Set([...previous, documentId])]);
    notifyLogisticsChanged(orderId);
  };

  if (view.state === "hidden") return null;
  if (view.state === "loading") return <p className="flex items-center gap-2 text-xs text-muted-foreground" role="status"><Loader2 className="size-3 animate-spin" />Consultando boletas…</p>;
  if (view.state === "error") return <p className="text-xs text-destructive" role="alert">{view.reason}</p>;
  return (
    <section className="space-y-3 rounded-lg border border-border p-3" aria-label="Seguimiento manual de otra agencia">
      <h5 className="flex items-center gap-2 text-xs font-semibold"><Truck className="size-4" />Otras agencias — {view.agency}</h5>
      <p className="text-[11px] text-muted-foreground">Seguimiento manual. La boleta logística no sustituye el voucher de pago.</p>
      {QA_UPLOAD && (
        <div className="space-y-2 rounded-md border border-border p-2">
          <label htmlFor={`manual-receipt-${orderId}`} className="block text-xs font-medium">Subir boleta de transporte</label>
          <input ref={selectedRef} id={`manual-receipt-${orderId}`} type="file"
            accept=".pdf,.jpg,.jpeg,.png,.webp" disabled={uploadBusy}
            onChange={(event) => {
              const next = event.target.files?.[0] ?? null;
              setUploadFile(next);
              requestKeyRef.current = newRequestKey();
              setUploadError(next && (next.size === 0 || next.size > MAX_SIZE || !ALLOWED_TYPES.has(next.type))
                ? "Selecciona una imagen o PDF de hasta 8 MB." : "");
            }} className="block w-full text-xs" />
          <p className="text-[11px] text-muted-foreground">Documento logístico; no valida el pago ni ejecuta OCR. Máximo 8 MB.</p>
          <Button type="button" size="sm" variant="outline" disabled={!uploadFile || uploadBusy || Boolean(uploadError)}
            onClick={() => void upload()}>{uploadBusy ? "Subiendo…" : "Registrar boleta"}</Button>
          {uploadError && <p role="alert" className="text-xs text-destructive">{uploadError}</p>}
        </div>
      )}
      <div className="space-y-2">
        <p className="flex items-center gap-2 text-xs font-semibold"><FileText className="size-4" />Boletas de transporte</p>
        {view.documents.length === 0 && <p className="text-xs text-muted-foreground">Aún no hay boletas registradas.</p>}
        {view.documents.map((doc) => (
          <div key={doc.id} className="flex items-center justify-between gap-2 rounded-md border border-border p-2">
            <span className="min-w-0 truncate text-xs">{doc.original_filename}</span>
            {documentLink?.id === doc.id ? (
              <a href={documentLink.url} target="_blank" rel="noopener noreferrer"
                className="shrink-0 rounded-md border border-input px-2 py-1 text-xs hover:bg-accent">
                Abrir boleta
              </a>
            ) : (
              <Button type="button" variant="outline" size="sm" className="h-7 text-xs"
                disabled={openingId !== null} onClick={() => void prepareDocument(doc.id)}>
                {openingId === doc.id ? "Consultando…" : "Ver"}
              </Button>
            )}
            {QA_SEND && (
              <Button type="button" variant="outline" size="sm" className="h-7 text-xs"
                disabled={sendingId !== null || sentDocumentIds.includes(doc.id) || blockedSendIds.includes(doc.id)}
                onClick={() => void sendReceipt(doc.id)}>
                {sendingId === doc.id ? "Enviando…" : sentDocumentIds.includes(doc.id) ? "Enviado" :
                  blockedSendIds.includes(doc.id) ? "Revisar envío" : "Enviar boleta"}
              </Button>
            )}
          </div>
        ))}
      </div>
      {sendError && <p role="alert" className="text-xs text-destructive">{sendError}</p>}
      {openError && <p role="alert" className="text-xs text-destructive">{openError}</p>}
    </section>
  );
}
