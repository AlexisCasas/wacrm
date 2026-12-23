"use client";

import { useEffect, useRef, useState } from "react";
import { Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { api, notifyLogisticsChanged } from "@/components/orders/logistics/api";

// FIN-FIX-03: the voucher is NOT a requirement; the server (can_close) is the only authority on eligibility. "Finalizar pedido": administrative closure of the logistics attention (NOT a physical delivery). Rendered ONLY at the very end of the scrollable
// content of the Inbox Logistica tab. The server decides who may (403 -> nothing is rendered, e.g. Comercial) and re-validates everything on click.
type State = { closed: boolean; can_close: boolean; voucher_validated?: boolean; cancelled: boolean; reason?: string | null; followup_enabled?: boolean; followup?: { status: string; reason: string | null } | null };
const FOLLOWUP_REASONS: Record<string, string> = {
  whatsapp_window_closed: "pasaron más de 24 horas desde el último mensaje del cliente",
  flow_not_found: "no existe el flow “Ofertas Herramientas”",
  flow_not_active: "el flow “Ofertas Herramientas” no está activo",
  flow_ambiguous: "hay más de un flow activo llamado “Ofertas Herramientas”",
  contact_paused_manually: "las automatizaciones del contacto están pausadas manualmente",
  other_open_order: "el contacto tiene otro pedido abierto",
  contact_blocked: "el contacto está bloqueado",
  active_flow_exists: "el contacto tiene otro flow en curso",
};
function followupText(f: { status: string; reason: string | null }): string {
  if (f.status === "sent") return "Ofertas Herramientas: enviado.";
  if (f.status === "uncertain") return "Ofertas Herramientas: no se pudo confirmar el envío. Revisa el chat; no se reenviará.";
  const why = f.reason ? ` (${FOLLOWUP_REASONS[f.reason] ?? f.reason})` : "";
  if (f.status === "failed") return `Ofertas Herramientas: no se envió${why}.`;
  return `Ofertas Herramientas: envío pendiente${why}.`;
}
const MESSAGES: Record<string, string> = {
  order_cancelled: "El pedido está cancelado.",
  already_delivered: "El pedido ya figura como entregado.",
  order_excluded: "El pedido no está disponible para finalizar.",
  not_authorized: "No tienes permiso para finalizar pedidos.",
};

export function FinalizeOrderButton({ orderId, onClosed }: { orderId: string; onClosed?: () => void }) {
  const [state, setState] = useState<State | "hidden" | "loading" | "error">("loading");
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");
  const inFlight = useRef(false);

  useEffect(() => {
    let cancelled = false;
    void api<State>(`/api/orders/logistics/orders/${orderId}/admin-close`).then((res) => {
      if (cancelled) return;
      if ([401, 403, 404].includes(res.status)) setState("hidden");
      else if (!res.ok || typeof res.body.can_close !== "boolean") setState("error");
      else setState(res.body);
    });
    return () => { cancelled = true; };
  }, [orderId]);

  if (state === "hidden" || state === "loading") return null;
  if (state === "error") return <p className="text-xs text-destructive" role="alert">No se pudo consultar el cierre del pedido.</p>;

  const reload = async () => {
    const res = await api<State>(`/api/orders/logistics/orders/${orderId}/admin-close`);
    if (res.ok && typeof res.body.can_close === "boolean") setState(res.body);
  };

  const retry = async () => {
    if (inFlight.current) return;
    inFlight.current = true;
    setBusy(true);
    setMessage("");
    const res = await api(`/api/orders/logistics/orders/${orderId}/admin-close/followup`, { method: "POST" });
    if (!res.ok) setMessage("No se pudo reintentar el envío.");
    await reload();
    inFlight.current = false;
    setBusy(false);
  };

  const finalize = async () => {
    if (inFlight.current || !state.can_close) return;
    if (!window.confirm(`¿Finalizar este pedido? La conversación volverá a Comercial y el pedido aparecerá como Finalizado. El cierre no registra pagos ni entrega física; cualquier saldo pendiente se conserva. Se detendrá el seguimiento Shalom. ${state.followup_enabled ? "Se reanudarán las automatizaciones del contacto y se enviará el flow “Ofertas Herramientas” si WhatsApp lo permite." : "No se enviará ningún mensaje al cliente."}`)) return;
    inFlight.current = true;
    setBusy(true);
    setMessage("");
    const res = await api<{ closed?: boolean }>(`/api/orders/logistics/orders/${orderId}/admin-close`, { method: "POST" });
    inFlight.current = false;
    setBusy(false);
    if (!res.ok) {
      const reason = res.body.error ?? "";
      if (res.status === 409 && MESSAGES[reason]) setState({ ...state, can_close: false, reason });
      setMessage(MESSAGES[reason] ?? "No se pudo finalizar el pedido. Actualiza la pantalla antes de reintentar.");
      return;
    }
    setState({ ...state, closed: true, can_close: false });
    notifyLogisticsChanged(orderId);
    onClosed?.();
    if (state.followup_enabled) await reload();
  };

  return (
    <section className="space-y-2 border-t pt-4" aria-label="Finalizar pedido">
      <Button type="button" className="w-full" disabled={!state.can_close || busy} onClick={() => void finalize()}>
        {busy ? <Loader2 className="mr-1 size-4 animate-spin" aria-hidden /> : null}
        {state.closed ? "Pedido finalizado" : "Finalizar pedido"}
      </Button>
      {state.closed && state.followup ? (
        <p className="text-[11px] text-muted-foreground" role="status">{followupText(state.followup)}</p>
      ) : null}
      {state.closed && state.followup?.status === "failed" ? (
        <Button type="button" variant="outline" className="w-full" disabled={busy} onClick={() => void retry()}>
          Reintentar envío
        </Button>
      ) : null}
      {!state.closed && !state.can_close && !message ? (
        <p className="text-[11px] text-muted-foreground">
          {MESSAGES[state.reason ?? ""] ?? "El pedido no está disponible para finalizar."}
        </p>
      ) : null}
      {message ? <p role="alert" className="text-xs text-destructive">{message}</p> : null}
    </section>
  );
}
