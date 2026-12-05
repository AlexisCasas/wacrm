"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { api, notifyLogisticsChanged } from "@/components/orders/logistics/api";
import { RESOLUTION_REASON_MAX, RESOLUTION_REASON_MIN } from "@/lib/orders/manual-receipt-resolution-rules";

// Supervisor-only review of uncertain / orphan receipt sends. It never sends
// anything: every action only records what the Supervisor verified. The server
// (RPC) enforces role, evidence and wait rules; this panel only reflects them.
// Availability is discovered from the API (403/404), so no build-time flag.
type Evidence = {
  dispatch_status?: string; error_code?: string | null; age_seconds?: number; provider_accepted?: boolean;
  candidate_count?: number; live_candidate_count?: number; wamid_matched?: boolean;
};
type HistoryEntry = { type: string; at: string; reason?: string; resolution?: string; actor_name?: string };
type DispatchReview = {
  dispatch_id: string; status: string; error_code: string | null; resolution: string | null; wamid: string | null;
  claimed_at: string; sending_at: string | null; finished_at: string | null; resolved_at: string | null;
  actor_name: string; resolved_by_name: string | null; evidence: Evidence;
  can_flag_interrupted: boolean; can_cancel_claim: boolean; can_resolve: boolean; history: HistoryEntry[];
};
type Review = { document: { original_filename: string }; dispatches: DispatchReview[] };
type Action = "flag" | "cancel" | "sent" | "not_sent";

const STATUS_LABEL: Record<string, string> = {
  claimed: "Reservado, sin enviar", sending: "Enviando (sin respuesta)", uncertain: "Incierto: no se sabe si llegó",
  sent: "Enviado", failed: "No enviado",
};
const ERRORS: Record<string, string> = {
  evidence_insufficient: "No hay evidencia suficiente para confirmar el envío. Verifica el identificador (wamid) en la conversación.",
  evidence_contradicts: "La evidencia contradice lo que intentas registrar. Revisa la conversación del cliente.",
  too_recent: "El envío es demasiado reciente. Espera antes de declararlo no enviado: la respuesta de Meta podría llegar tarde.",
  wamid_in_use: "Ese identificador ya está asociado a otro envío.",
  reason_required: `Escribe un motivo de al menos ${RESOLUTION_REASON_MIN} caracteres.`,
  wamid_required: "Indica el identificador (wamid) del mensaje enviado.",
  not_uncertain: "Este envío ya no está en estado incierto. Actualiza la pantalla.",
  not_stale: "Todavía es muy pronto para marcarlo. Espera unos minutos.",
  not_sending: "Este envío ya no está en curso. Actualiza la pantalla.",
  not_claimed: "Este envío ya no está solo reservado. Actualiza la pantalla.",
  claim_changed: "El estado cambió mientras lo revisabas. Actualiza la pantalla.",
  not_authorized: "Solo un Supervisor puede resolver envíos inciertos.",
  rate_limited: "Demasiados intentos seguidos. Espera un minuto.",
};
const ACTION_PATH: Record<Action, string> = {
  flag: "flag-interrupted", cancel: "cancel-abandoned", sent: "resolve", not_sent: "resolve",
};

function when(value: string | null): string {
  return value ? new Date(value).toLocaleString("es-PE") : "—";
}

export function ManualReceiptResolutionPanel({ orderId, documentId }: { orderId: string; documentId: string }) {
  const [state, setState] = useState<"loading" | "hidden" | "supervisor_needed" | "error" | "ready">("loading");
  const [review, setReview] = useState<Review | null>(null);
  const [active, setActive] = useState<{ id: string; action: Action } | null>(null);
  const [reason, setReason] = useState("");
  const [wamid, setWamid] = useState("");
  const [checked, setChecked] = useState(false);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");
  const base = `/api/orders/logistics/orders/${orderId}/manual-carrier-documents/${documentId}`;
  // One key per intent: a double click or retry is the same operation.
  const submitting = useRef(false);

  const apply = useCallback((res: Awaited<ReturnType<typeof api<Review>>>) => {
    if (res.status === 403 && res.body.error === "not_authorized") { setState("supervisor_needed"); return; }
    if ([401, 403, 404].includes(res.status)) { setState("hidden"); return; }
    if (!res.ok || !Array.isArray(res.body.dispatches)) { setState("error"); return; }
    setReview(res.body);
    setState("ready");
  }, []);

  useEffect(() => {
    let cancelled = false;
    void api<Review>(`${base}/resolution-review`).then((res) => { if (!cancelled) apply(res); });
    return () => { cancelled = true; };
  }, [base, apply]);

  const start = (id: string, action: Action) => {
    setActive({ id, action }); setReason(""); setWamid(""); setChecked(false); setMessage("");
  };

  const submit = async () => {
    if (!active || busy || submitting.current) return;
    const text = reason.trim();
    if (text.length < RESOLUTION_REASON_MIN || text.length > RESOLUTION_REASON_MAX) { setMessage(ERRORS.reason_required); return; }
    if (active.action === "sent" && !wamid.trim()) { setMessage(ERRORS.wamid_required); return; }
    if ((active.action === "sent" || active.action === "not_sent") && !checked) {
      setMessage("Confirma que revisaste la conversación del cliente."); return;
    }
    submitting.current = true;
    setBusy(true); setMessage("");
    const payload: Record<string, unknown> = { dispatch_id: active.id, reason: text };
    if (active.action === "sent" || active.action === "not_sent") {
      payload.resolution = active.action === "sent" ? "confirmed_sent" : "confirmed_not_sent";
      payload.confirmed_checked = true;
      if (active.action === "sent") payload.wamid = wamid.trim();
    }
    const res = await api<{ changed?: boolean; status?: string; wait_seconds?: number }>(`${base}/${ACTION_PATH[active.action]}`, {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(payload),
    });
    submitting.current = false;
    setBusy(false);
    if (!res.ok) {
      const text2 = ERRORS[res.status === 429 ? "rate_limited" : res.body.error ?? ""] ?? "No se pudo registrar. Actualiza la pantalla antes de reintentar; no se reenvió nada.";
      setMessage(typeof res.body.wait_seconds === "number" ? `${text2} (aprox. ${Math.ceil(res.body.wait_seconds / 60)} min)` : text2);
      return;
    }
    setActive(null);
    setMessage("Registrado. No se envió ningún mensaje al cliente.");
    apply(await api<Review>(`${base}/resolution-review`));
    notifyLogisticsChanged(orderId);
  };

  if (state === "hidden") return null;
  if (state === "loading") return <p className="flex items-center gap-2 text-[11px] text-muted-foreground" role="status"><Loader2 className="size-3 animate-spin" />Consultando envío…</p>;
  if (state === "supervisor_needed") {
    return <p className="rounded-md border border-border p-2 text-[11px] text-muted-foreground" role="status">
      No se pudo confirmar si el cliente recibió esta boleta. Avisa a un Supervisor: solo un Supervisor puede resolverlo. No se reenviará automáticamente.</p>;
  }
  if (state === "error" || !review) return <p className="text-[11px] text-destructive" role="alert">No se pudo consultar el envío. Reintenta en un momento.</p>;

  const open = review.dispatches.filter((d) => ["claimed", "sending", "uncertain"].includes(d.status));
  return (
    <div className="space-y-2 rounded-md border border-amber-500/50 p-2" aria-label="Resolución de envío incierto (Supervisor)">
      <p className="text-xs font-semibold">Envío por resolver — {review.document.original_filename}</p>
      <p className="text-[11px] text-muted-foreground">Revisa la conversación del cliente. Registrar una resolución no envía ni reenvía mensajes.</p>
      {open.length === 0 && <p className="text-[11px]">No hay envíos abiertos para esta boleta.</p>}
      {review.dispatches.map((d) => (
        <div key={d.dispatch_id} className="space-y-1 rounded border border-border p-2 text-[11px]">
          <p><span className="font-medium">{STATUS_LABEL[d.status] ?? d.status}</span> · iniciado por {d.actor_name} · {when(d.claimed_at)}</p>
          {d.resolved_at && <p>Resuelto {when(d.resolved_at)}{d.resolved_by_name ? ` por ${d.resolved_by_name}` : ""} ({d.resolution})</p>}
          {d.status === "uncertain" && (
            <p className="text-muted-foreground">
              Evidencia: {d.evidence.wamid_matched ? "mensaje encontrado en la conversación" :
                d.evidence.provider_accepted ? "WhatsApp aceptó el mensaje (falta registrarlo)" :
                (d.evidence.live_candidate_count ?? 0) > 0 ? "hay mensajes candidatos en la conversación" : "sin rastro del mensaje"}
              {typeof d.evidence.age_seconds === "number" ? ` · hace ${Math.floor(d.evidence.age_seconds / 60)} min` : ""}
            </p>
          )}
          {d.history.length > 0 && (
            <ul className="list-disc pl-4 text-muted-foreground">
              {d.history.map((h, i) => <li key={i}>{when(h.at)} · {h.type}{h.actor_name ? ` · ${h.actor_name}` : ""}{h.reason ? ` · ${h.reason}` : ""}</li>)}
            </ul>
          )}
          <div className="flex flex-wrap gap-2 pt-1">
            {d.can_flag_interrupted && <Button type="button" size="sm" variant="outline" className="h-7 text-xs" disabled={busy} onClick={() => start(d.dispatch_id, "flag")}>Marcar como interrumpido</Button>}
            {d.can_cancel_claim && <Button type="button" size="sm" variant="outline" className="h-7 text-xs" disabled={busy} onClick={() => start(d.dispatch_id, "cancel")}>Cancelar reserva abandonada</Button>}
            {d.can_resolve && <Button type="button" size="sm" variant="outline" className="h-7 text-xs" disabled={busy} onClick={() => start(d.dispatch_id, "sent")}>Confirmar enviado</Button>}
            {d.can_resolve && <Button type="button" size="sm" variant="outline" className="h-7 text-xs" disabled={busy} onClick={() => start(d.dispatch_id, "not_sent")}>Confirmar no enviado</Button>}
          </div>
          {active?.id === d.dispatch_id && (
            <div role="dialog" aria-label="Registrar resolución" className="space-y-2 rounded border border-border p-2">
              {active.action === "sent" && (<>
                <label htmlFor={`res-wamid-${d.dispatch_id}`} className="block text-xs font-medium">Identificador del mensaje (wamid)</label>
                <input id={`res-wamid-${d.dispatch_id}`} value={wamid} maxLength={200} disabled={busy}
                  onChange={(e) => setWamid(e.target.value)} className="block w-full rounded border border-input bg-background p-1 text-xs" />
              </>)}
              <label htmlFor={`res-reason-${d.dispatch_id}`} className="block text-xs font-medium">Motivo (obligatorio, mínimo {RESOLUTION_REASON_MIN} caracteres)</label>
              <textarea id={`res-reason-${d.dispatch_id}`} value={reason} maxLength={RESOLUTION_REASON_MAX} rows={2} disabled={busy}
                onChange={(e) => setReason(e.target.value)} className="block w-full rounded border border-input bg-background p-1 text-xs" />
              {(active.action === "sent" || active.action === "not_sent") && (
                <label className="flex items-start gap-2 text-[11px]">
                  <input type="checkbox" checked={checked} disabled={busy} onChange={(e) => setChecked(e.target.checked)} />
                  <span>{active.action === "sent" ? "Verifiqué en la conversación que el cliente recibió esta boleta." :
                    "Verifiqué en la conversación y en WhatsApp que el cliente NO recibió esta boleta."}</span>
                </label>
              )}
              <div className="flex gap-2">
                <Button type="button" size="sm" disabled={busy} onClick={() => void submit()}>{busy ? "Registrando…" : "Confirmar"}</Button>
                <Button type="button" size="sm" variant="outline" disabled={busy} onClick={() => setActive(null)}>Cancelar</Button>
              </div>
            </div>
          )}
        </div>
      ))}
      {message && <p role="status" className="text-xs">{message}</p>}
    </div>
  );
}

