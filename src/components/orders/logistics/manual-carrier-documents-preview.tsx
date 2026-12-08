"use client";

import { correctionRejected, receiptSendMessage, receiptSendNothingSent, receiptWithdrawMessage } from "@/lib/orders/manual-carrier-error-messages";
import { useEffect, useRef, useState } from "react";
import { FileText, Loader2, MoreHorizontal, Truck } from "lucide-react";
import { Button } from "@/components/ui/button";
import { api, newRequestKey, notifyLogisticsChanged } from "@/components/orders/logistics/api";
import { ManualReceiptResolutionPanel } from "@/components/orders/logistics/manual-receipt-resolution-panel";

// Dedicated read-only panel for manually tracked agencies. No Shalom API,
// payment mutations, document upload, WhatsApp actions or external links
// are triggered automatically. NOT mounted until local QA validates the flow.
type Mode = { tracking_mode: "shalom" | "manual"; manual_agency_name: string | null };
type Document = { id: string; original_filename: string; mime_type: string; created_at: string; sent?: boolean; open?: boolean; failed?: boolean; delivered?: boolean };
type WithdrawnDocument = Document & { withdrawn_at: string; withdrawn_reason: string };
type WithdrawalEntry = { id: string; document_id: string; original_filename: string | null; reason: string; actor_name: string | null; actor_role: string; was_sent: boolean; created_at: string };
const REASON_MAX = 500;
const QA_UPLOAD = (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED === "true" &&
  process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED === "true") ||
  (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
   process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_UPLOAD === "true");
const QA_SEND = (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED === "true" &&
  process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED === "true") ||
  (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
   process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_SEND === "true");
// OLVA-FIX-02: correction actions. Public flags are build-time; the server flag is independent.
const QA_WITHDRAW = (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED === "true" &&
  process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED === "true") ||
  (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
   process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_CORRECTIONS === "true");
const MAX_SIZE = 8 * 1024 * 1024;
const ALLOWED_TYPES = new Set(["application/pdf", "image/jpeg", "image/png", "image/webp"]);
type View =
  | { state: "loading" }
  | { state: "hidden" }
  | { state: "error"; reason: string }
  | { state: "manual"; agency: string; documents: Document[]; withdrawn: WithdrawnDocument[] };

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
  const withdrawKeysRef = useRef<Record<string, string>>({});
  const [isSupervisor, setIsSupervisor] = useState(false);
  const [menuId, setMenuId] = useState<string | null>(null);
  const [withdrawId, setWithdrawId] = useState<string | null>(null);
  const [withdrawReason, setWithdrawReason] = useState("");
  const [withdrawAck, setWithdrawAck] = useState(false);
  const [withdrawBusy, setWithdrawBusy] = useState(false);
  const [withdrawError, setWithdrawError] = useState("");
  const [withdrawNotice, setWithdrawNotice] = useState("");
  const [history, setHistory] = useState<WithdrawalEntry[]>([]);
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
      const docs = await api<{ documents: Document[]; withdrawn_documents?: WithdrawnDocument[] }>(
        `/api/orders/logistics/orders/${orderId}/manual-carrier-documents`,
      );
      if (cancelled) return;
      if (!docs.ok || !Array.isArray(docs.body.documents)) {
        setView({ state: "error", reason: "No se pudieron consultar las boletas logísticas." });
        return;
      }
      setView({
        state: "manual", agency: mode.body.manual_agency_name, documents: docs.body.documents,
        withdrawn: Array.isArray(docs.body.withdrawn_documents) ? docs.body.withdrawn_documents : [],
      });
      if (QA_WITHDRAW) {
        const [who, corrections] = await Promise.all([
          api<{ can_reopen?: boolean }>(`/api/orders/logistics/orders/${orderId}/manual-status`),
          api<{ receipt_withdrawals?: WithdrawalEntry[] }>(`/api/orders/logistics/orders/${orderId}/manual-corrections`),
        ]);
        if (cancelled) return;
        setIsSupervisor(who.ok && who.body.can_reopen === true);
        setHistory(corrections.ok && Array.isArray(corrections.body.receipt_withdrawals) ? corrections.body.receipt_withdrawals : []);
      }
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
        sentDocumentIds.includes(documentId) || blockedSendIds.includes(documentId) ||
        view.documents.some((d) => d.id === documentId && (d.sent === true || d.open === true))) return;
    if (!window.confirm("¿Enviar esta boleta de transporte por WhatsApp como imagen o documento normal? No se enviará ninguna plantilla. Solo funciona si la ventana de atención de WhatsApp está abierta. No valida el pago.")) return;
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
    // A successful HTTP request means Meta accepted the message, NOT that it was delivered.
    delete sendKeysRef.current[documentId];
    setSentDocumentIds((previous) => [...new Set([...previous, documentId])]);
    notifyLogisticsChanged(orderId);
  };

  const refreshDelivery = async () => {
    if (view.state !== "manual" || sendingId !== null) return;
    const response = await api<{ documents: Document[]; withdrawn_documents?: WithdrawnDocument[] }>(
      `/api/orders/logistics/orders/${orderId}/manual-carrier-documents`,
    );
    if (!response.ok || !Array.isArray(response.body.documents)) {
      setSendError("No se pudo actualizar el estado de entrega. Reintenta sin enviar de nuevo.");
      return;
    }
    setView((previous) => previous.state !== "manual" ? previous : ({
      ...previous,
      documents: response.body.documents,
      withdrawn: Array.isArray(response.body.withdrawn_documents) ? response.body.withdrawn_documents : [],
    }));
    // Reset UI-only HTTP acceptance markers after fetching authoritative ledger state.
    setSentDocumentIds([]);
    setBlockedSendIds([]);
    setSendError("");
    notifyLogisticsChanged(orderId);
  };

  const openWithdraw = (documentId: string) => {
    setMenuId(null);
    setWithdrawId(documentId);
    setWithdrawReason("");
    setWithdrawAck(false);
    setWithdrawError("");
    setWithdrawNotice("");
  };

  const withdraw = async () => {
    if (!QA_WITHDRAW || view.state !== "manual" || !withdrawId || withdrawBusy) return;
    const target = view.documents.find((d) => d.id === withdrawId);
    const reason = withdrawReason.trim();
    if (!target || reason.length === 0 || reason.length > REASON_MAX) {
      setWithdrawError("Escribe el motivo de la corrección (máximo 500 caracteres).");
      return;
    }
    if (target.sent && !withdrawAck) {
      setWithdrawError("Confirma que entiendes que el mensaje ya enviado al cliente no se puede deshacer.");
      return;
    }
    const key = withdrawKeysRef.current[withdrawId] ?? newRequestKey();
    withdrawKeysRef.current[withdrawId] = key;
    setWithdrawBusy(true);
    setWithdrawError("");
    const result = await api<{ status: string }>(
      `/api/orders/logistics/orders/${orderId}/manual-carrier-documents/${withdrawId}/withdraw`,
      { method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ request_key: key, reason, acknowledge_sent: target.sent === true && withdrawAck }) },
    );
    setWithdrawBusy(false);
    if (!result.ok || result.body.status !== "withdrawn") {
      setWithdrawError(receiptWithdrawMessage(result));
      // A definite refusal changed nothing; an uncertain answer keeps the key so a retry is the same operation.
      if (correctionRejected(result)) delete withdrawKeysRef.current[withdrawId];
      return;
    }
    delete withdrawKeysRef.current[withdrawId];
    setView((prior) => prior.state === "manual" ? {
      ...prior,
      documents: prior.documents.filter((d) => d.id !== withdrawId),
      withdrawn: [{ ...target, withdrawn_at: new Date().toISOString(), withdrawn_reason: reason }, ...prior.withdrawn],
    } : prior);
    setWithdrawId(null);
    setWithdrawNotice("Boleta retirada. Queda en el historial y ya no se puede elegir ni enviar. Puedes registrar una boleta nueva.");
    const corrections = await api<{ receipt_withdrawals?: WithdrawalEntry[] }>(`/api/orders/logistics/orders/${orderId}/manual-corrections`);
    if (corrections.ok && Array.isArray(corrections.body.receipt_withdrawals)) setHistory(corrections.body.receipt_withdrawals);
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
                disabled={sendingId !== null || doc.sent === true || doc.open === true || sentDocumentIds.includes(doc.id) || blockedSendIds.includes(doc.id)}
                onClick={() => void sendReceipt(doc.id)}>
                {sendingId === doc.id ? "Enviando…" : doc.delivered === true ? "Entregado" : sentDocumentIds.includes(doc.id) || doc.sent === true ? "Aceptado por Meta" :
                  blockedSendIds.includes(doc.id) || doc.open === true ? "Revisar envío" : doc.failed === true ? "Reenviar boleta" : "Enviar boleta"}
              </Button>
            )}
            {doc.sent === true && doc.delivered !== true &&
              <p className="text-xs text-muted-foreground">Meta aceptó el archivo; la entrega todavía no está confirmada. Actualiza el estado antes de marcar Procesado.</p>}
            {doc.failed === true && <p role="alert" className="text-xs text-destructive">Meta rechazó la entrega. Solicita que el cliente escriba para abrir la ventana de 24 horas y reintenta solo cuando esté abierta.</p>}
            {QA_WITHDRAW && (
              <div className="relative shrink-0">
                <Button type="button" variant="outline" size="sm" className="h-7 px-2 text-xs"
                  aria-label={`Acciones de la boleta ${doc.original_filename}`} aria-haspopup="menu"
                  aria-expanded={menuId === doc.id}
                  onClick={() => setMenuId(menuId === doc.id ? null : doc.id)}>
                  <MoreHorizontal className="size-3" />
                </Button>
                {menuId === doc.id && (
                  <div role="menu" className="absolute right-0 z-10 mt-1 w-56 rounded-md border border-border bg-background p-1 shadow">
                    <button type="button" role="menuitem"
                      className="block w-full rounded px-2 py-1 text-left text-xs hover:bg-accent disabled:cursor-not-allowed disabled:opacity-60"
                      disabled={doc.open === true || (doc.sent === true && !isSupervisor)}
                      onClick={() => openWithdraw(doc.id)}>
                      Retirar boleta
                    </button>
                    {doc.open === true && <p className="px-2 py-1 text-[11px] text-muted-foreground">Hay un envío sin conciliar. Resuélvelo antes de retirarla.</p>}
                    {doc.open !== true && doc.sent === true && !isSupervisor && <p className="px-2 py-1 text-[11px] text-muted-foreground">Ya se envió al cliente: requiere revisión de un Supervisor.</p>}
                  </div>
                )}
              </div>
            )}
          </div>
        ))}
        {view.documents.filter((doc) => doc.open === true || blockedSendIds.includes(doc.id)).map((doc) => (
          <ManualReceiptResolutionPanel key={`resolution-${doc.id}`} orderId={orderId} documentId={doc.id} />
        ))}
      </div>
      {QA_WITHDRAW && withdrawId && (() => {
        const target = view.documents.find((d) => d.id === withdrawId);
        if (!target) return null;
        return (
          <div role="dialog" aria-label="Retirar boleta" className="space-y-2 rounded-md border border-destructive/40 p-2">
            <p className="text-xs font-semibold">Retirar boleta: {target.original_filename}</p>
            <p className="text-[11px] text-muted-foreground">
              La boleta quedará en el historial, no se borra ningún archivo y ya no se podrá elegir ni enviar. Podrás subir una nueva.
            </p>
            <label htmlFor={`withdraw-reason-${orderId}`} className="block text-xs font-medium">Motivo de corrección</label>
            <textarea id={`withdraw-reason-${orderId}`} value={withdrawReason} maxLength={REASON_MAX} rows={2}
              disabled={withdrawBusy} onChange={(e) => setWithdrawReason(e.target.value)}
              className="block w-full rounded border border-input bg-background p-1 text-xs" />
            {target.sent === true && (
              <label className="flex items-start gap-2 text-[11px]">
                <input type="checkbox" checked={withdrawAck} disabled={withdrawBusy}
                  onChange={(e) => setWithdrawAck(e.target.checked)} />
                <span>Esta boleta ya se envió al cliente por WhatsApp. Entiendo que retirarla no deshace ese mensaje.</span>
              </label>
            )}
            <div className="flex gap-2">
              <Button type="button" size="sm" variant="destructive" disabled={withdrawBusy || withdrawReason.trim().length === 0}
                onClick={() => void withdraw()}>{withdrawBusy ? "Retirando…" : "Confirmar retiro"}</Button>
              <Button type="button" size="sm" variant="outline" disabled={withdrawBusy}
                onClick={() => setWithdrawId(null)}>Cancelar</Button>
            </div>
            {withdrawError && <p role="alert" className="text-xs text-destructive">{withdrawError}</p>}
          </div>
        );
      })()}
      {withdrawNotice && <p role="status" className="text-xs">{withdrawNotice}</p>}
      {QA_WITHDRAW && view.withdrawn.length > 0 && (
        <div className="space-y-1" aria-label="Historial de boletas retiradas">
          <p className="text-xs font-semibold">Boletas retiradas</p>
          {view.withdrawn.map((doc) => {
            const entry = history.find((h) => h.document_id === doc.id);
            return (
              <p key={doc.id} className="rounded-md border border-border p-2 text-[11px] text-muted-foreground">
                <span className="font-medium text-foreground">{doc.original_filename}</span> — retirada{" "}
                {new Date(doc.withdrawn_at).toLocaleString("es-PE")}
                {entry?.actor_name ? ` por ${entry.actor_name}` : ""}. Motivo: {doc.withdrawn_reason}
                {entry?.was_sent ? " (ya enviada al cliente)" : ""}
              </p>
            );
          })}
        </div>
      )}
      {QA_SEND && <Button type="button" variant="outline" size="sm"
        disabled={sendingId !== null}
        onClick={() => void refreshDelivery()}>Actualizar estado de entrega</Button>}
      {sendError && <p role="alert" className="text-xs text-destructive">{sendError}</p>}
      {openError && <p role="alert" className="text-xs text-destructive">{openError}</p>}
    </section>
  );
}
