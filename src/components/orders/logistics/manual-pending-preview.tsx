"use client";

import { useCallback, useState } from "react";
import { ChevronDown, ChevronUp, Loader2, Truck } from "lucide-react";

import { Button } from "@/components/ui/button";
import { api } from "@/components/orders/logistics/api";

// Standalone, read-only QA preview. This NEVER changes the existing Confirmados
// search, state, financial filters, exclusions, or Shalom API.
type ManualOrder = {
  id: string;
  customer_name: string;
  product_summary: string;
  confirmed_at: string;
  manual_agency_name: string;
  manual_tracking_status: "pending" | "packing" | "processed";
};

type ManualPage = {
  orders: ManualOrder[];
  next_cursor: string | null;
};

export function ManualPendingPreview() {
  const [expanded, setExpanded] = useState(false);
  const [orders, setOrders] = useState<ManualOrder[]>([]);
  const [nextCursor, setNextCursor] = useState<string | null>(null);
  const [loaded, setLoaded] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const load = useCallback(async (reset: boolean) => {
    if (busy) return;
    setBusy(true);
    setError(null);
    const params = new URLSearchParams({ limit: "20" });
    if (!reset && nextCursor) params.set("cursor", nextCursor);
    const result = await api<ManualPage>(`/api/orders/logistics/manual-pending?${params.toString()}`);
    setBusy(false);
    if (!result.ok || !Array.isArray(result.body.orders) ||
      (result.body.next_cursor !== null && typeof result.body.next_cursor !== "string")) {
      setError("No se pudo consultar el seguimiento manual.");
      return;
    }
    const rows = result.body.orders;
    if (rows.some((order) => order.manual_tracking_status === undefined ||
      typeof order.id !== "string" || typeof order.manual_agency_name !== "string")) {
      setError("La respuesta contiene datos de seguimiento incompletos.");
      return;
    }
    setOrders((prev) => {
      if (reset) return rows;
      const seen = new Set(prev.map((o) => o.id));
      return [...prev, ...rows.filter((order) => !seen.has(order.id))];
    });
    setNextCursor(result.body.next_cursor);
    setLoaded(true);
  }, [busy, nextCursor]);

  const toggle = () => {
    const willOpen = !expanded;
    setExpanded(willOpen);
    if (willOpen && !loaded && !busy) void load(true);
  };

  return (
    <section className="rounded-lg border border-border p-3" aria-label="Seguimientos manuales de otras agencias">
      <div className="flex items-center justify-between gap-2">
        <div className="flex items-center gap-2">
          <Truck className="size-4 text-primary" aria-hidden />
          <div>
            <p className="text-sm font-medium">Seguimientos manuales</p>
            <p className="text-[11px] text-muted-foreground">Olva y otras agencias · Solo consulta (QA)</p>
          </div>
        </div>
        <Button type="button" size="sm" variant="outline" aria-expanded={expanded}
          aria-controls="manual-carriers-preview-list" onClick={toggle}>
          {expanded ? <ChevronUp className="size-4" /> : <ChevronDown className="size-4" />}
          {expanded ? "Ocultar" : "Ver pendientes"}
        </Button>
      </div>
      {expanded && (
        <div id="manual-carriers-preview-list" className="mt-3 space-y-2">
          {busy && <p role="status" className="flex items-center gap-2 text-xs text-muted-foreground">
            <Loader2 className="size-3.5 animate-spin" /> Consultando pedidos…
          </p>}
          {error && <div className="flex items-center justify-between gap-2">
            <p role="alert" className="text-xs text-destructive">{error}</p>
            <Button size="sm" variant="outline" onClick={() => void load(true)} disabled={busy}>Reintentar</Button>
          </div>}
          {loaded && !error && orders.length === 0 &&
            <p className="text-xs text-muted-foreground">No hay pedidos manuales pendientes.</p>}
          {orders.map((order) => (
            <div key={order.id} className="flex flex-col gap-1 rounded-md border border-border p-2 text-xs sm:flex-row sm:items-center sm:justify-between">
              <div className="min-w-0">
                <p className="truncate font-medium">{order.customer_name || "Pedido"}</p>
                <p className="truncate text-muted-foreground">{order.manual_agency_name} · {order.product_summary || "Sin detalle"}</p>
              </div>
              <span className="shrink-0 rounded-md bg-muted px-2 py-1 text-muted-foreground">
                {order.manual_tracking_status === "processed" ? "Procesado" :
                  order.manual_tracking_status === "packing" ? "Embalaje" : "Pendiente"}
              </span>
            </div>
          ))}
          {loaded && nextCursor && <Button type="button" variant="outline" size="sm"
            disabled={busy} onClick={() => void load(false)}>Ver más pedidos</Button>}
          <p className="text-[11px] text-muted-foreground">
            Los pedidos finalizados no aparecen. Esta vista no altera los filtros de Shalom.
          </p>
        </div>
      )}
    </section>
  );
}
