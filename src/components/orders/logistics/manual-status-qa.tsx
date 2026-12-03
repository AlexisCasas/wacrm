"use client";

import { useCallback, useEffect, useState } from "react";
import { Button } from "@/components/ui/button"
import { isManualStatusQaVisible } from "@/lib/orders/manual-qa-visibility";
import { api, LOGISTICS_CHANGED_EVENT, notifyLogisticsChanged } from "@/components/orders/logistics/api";

type ManualState = "pending" | "packing" | "processed" | "in_transit" | "at_destination" | "finalized";
type StatusView = { status: ManualState; can_reopen: boolean };

export function ManualStatusQa({ orderId }: { orderId: string }) {
  const qaStatus = isManualStatusQaVisible();
  const [status, setStatus] = useState<StatusView | null>(null);
  const [busy, setBusy] = useState(false);
  const [blocked, setBlocked] = useState(false);
  const [error, setError] = useState("");
  const [reason, setReason] = useState("");

  const load = useCallback(async () => {
    const response = await api<StatusView>(
      `/api/orders/logistics/orders/${orderId}/manual-status`,
    );
    if (!response.ok || !["pending", "packing", "processed", "in_transit", "at_destination", "finalized"].includes(response.body.status) ||
        typeof response.body.can_reopen !== "boolean") {
      setBlocked(true);
      setError("No se pudo verificar el estado manual. Acciones bloqueadas.");
      return;
    }
    setStatus(response.body);
    setBlocked(false);
    setError("");
  }, [orderId]);

  useEffect(() => {
    if (!qaStatus) return;
    const handle = setTimeout(() => void load(), 0);
    const changed = (event: Event) => {
      if ((event as CustomEvent<{ orderId?: string }>).detail?.orderId === orderId) void load();
    };
    window.addEventListener(LOGISTICS_CHANGED_EVENT, changed);
    return () => {
      clearTimeout(handle);
      window.removeEventListener(LOGISTICS_CHANGED_EVENT, changed);
    };
  }, [load, orderId, qaStatus]);

  const transition = async (action: "mark_in_transit" | "mark_at_destination" | "finalize" | "reopen") => {
    if (!status || blocked || busy) return;
    if (action === "mark_in_transit" && status.status !== "processed") return;
    if (action === "mark_at_destination" && status.status !== "in_transit") return;
    if (action === "finalize" && status.status !== "at_destination") return;
    if (action === "reopen" && (!status.can_reopen || status.status !== "finalized" ||
        !reason.trim() || reason.length > 500 || /[\u0000-\u001f\u007f-\u009f]/u.test(reason))) return;
    const message = action === "mark_in_transit" ? "¿Marcar el pedido manual como En tránsito?"
      : action === "mark_at_destination" ? "¿Marcar el pedido manual como En destino?"
      : action === "finalize" ? "¿Marcar este pedido manual como Finalizado?"
      : "¿Reabrir este pedido manual a Procesado? El motivo quedará registrado.";
    if (!window.confirm(message)) return;
    setBusy(true);
    setError("");
    const response = await api<{ status: ManualState; changed: boolean }>(
      `/api/orders/logistics/orders/${orderId}/manual-status`,
      { method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({
          action, ...(action === "reopen" ? { reason: reason.trim() } : {}),
        }) },
    );
    if (!response.ok || response.body.status !== (action === "mark_in_transit" ? "in_transit" : action === "mark_at_destination" ? "at_destination" : action === "finalize" ? "finalized" : "processed")) {
      setBlocked(true);
      setError("Cambio no confirmado. Vuelve a consultar el estado antes de intentarlo otra vez.");
      setBusy(false);
      return;
    }
    setReason("");
    await load();
    setBusy(false);
    notifyLogisticsChanged(orderId);
  };

  if (!qaStatus) return null;
  return (
    <section className="space-y-3 rounded-lg border border-border p-3"
      aria-label="Estado de seguimiento manual — QA">
      <h5 className="text-xs font-semibold">Estado manual de la agencia</h5>
      {status && <p className="text-xs">Estado actual: <strong>{status.status === "finalized" ? "Finalizado" :
        status.status === "at_destination" ? "En destino" : status.status === "in_transit" ? "En tránsito" :
        status.status === "processed" ? "Procesado" : status.status === "packing" ? "En embalaje" : "Pendiente"}</strong></p>}
      {!status && <p className="text-xs text-muted-foreground">Consultando estado manual…</p>}
      {status?.status === "processed" && !blocked && (
        <Button type="button" size="sm" variant="outline" disabled={busy}
          onClick={() => void transition("mark_in_transit")}>Marcar En tránsito</Button>
      )}
      {status?.status === "in_transit" && !blocked && (
        <Button type="button" size="sm" variant="outline" disabled={busy}
          onClick={() => void transition("mark_at_destination")}>Marcar En destino</Button>
      )}
      {status?.status === "at_destination" && !blocked && (
        <Button type="button" size="sm" variant="outline" disabled={busy}
          onClick={() => void transition("finalize")}>Finalizar pedido manual</Button>
      )}
      {status?.status === "finalized" && status.can_reopen && !blocked && (
        <div className="space-y-2">
          <label htmlFor={`reopen-reason-${orderId}`} className="block text-xs">Motivo de reapertura (supervisor)</label>
          <textarea id={`reopen-reason-${orderId}`} value={reason} maxLength={500}
            disabled={busy} onChange={e => setReason(e.target.value)}
            className="min-h-16 w-full rounded-md border border-input bg-background p-2 text-xs" />
          <Button type="button" size="sm" variant="outline"
            disabled={busy || !reason.trim() || /[\u0000-\u001f\u007f-\u009f]/u.test(reason)}
            onClick={() => void transition("reopen")}>Reabrir a Procesado</Button>
        </div>
      )}
      {error && <p role="alert" className="text-xs text-destructive">{error}</p>}
      {blocked && <Button type="button" size="sm" variant="outline" disabled={busy}
        onClick={() => void load()}>Reconsultar estado</Button>}
      <p className="text-[11px] text-amber-400">
        Solo QA aislado. Finalizado no activa Shalom; la reapertura exige supervisor y motivo.
      </p>
    </section>
  );
}
