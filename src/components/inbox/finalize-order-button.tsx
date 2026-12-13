"use client";

import { useEffect, useRef, useState } from "react";
import { Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { api, notifyLogisticsChanged } from "@/components/orders/logistics/api";

// "Finalizar pedido": administrative closure of the logistics attention (NOT a physical delivery). Rendered ONLY at the very end of the scrollable
// content of the Inbox Logistica tab. The server decides who may (403 -> nothing is rendered, e.g. Comercial) and re-validates everything on click.
type State = { closed: boolean; can_close: boolean; voucher_validated: boolean; cancelled: boolean; reason?: string | null };
const MESSAGES: Record<string, string> = {
  voucher_not_validated: "El voucher todavía no está validado.",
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

  const finalize = async () => {
    if (inFlight.current || !state.can_close) return;
    if (!window.confirm("¿Finalizar este pedido? La conversación volverá a Comercial y el pedido aparecerá como Finalizado. El cierre no registra pagos ni entrega física; cualquier saldo pendiente se conserva. Se detendrá el seguimiento Shalom. No se enviará ningún mensaje al cliente.")) return;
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
  };

  return (
    <section className="space-y-2 border-t pt-4" aria-label="Finalizar pedido">
      <Button type="button" className="w-full" disabled={!state.can_close || busy} onClick={() => void finalize()}>
        {busy ? <Loader2 className="mr-1 size-4 animate-spin" aria-hidden /> : null}
        {state.closed ? "Pedido finalizado" : "Finalizar pedido"}
      </Button>
      {!state.closed && !state.can_close && !message ? (
        <p className="text-[11px] text-muted-foreground">
          {state.reason === "voucher_not_validated" || (!state.reason && !state.voucher_validated)
            ? "Disponible cuando el voucher esté validado."
            : MESSAGES[state.reason ?? ""] ?? "El pedido no está disponible para finalizar."}
        </p>
      ) : null}
      {message ? <p role="alert" className="text-xs text-destructive">{message}</p> : null}
    </section>
  );
}
