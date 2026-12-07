"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { ChevronDown, ChevronUp, Loader2, Truck } from "lucide-react";

import { Button } from "@/components/ui/button";
import { api, LOGISTICS_CHANGED_EVENT } from "@/components/orders/logistics/api";
import { CarrierOrderSections } from "@/components/orders/logistics/carrier-order-sections";
import { mergeManualPendingRows, parseManualPendingPage, type ManualPendingRow } from "@/lib/orders/manual-pending-page";

const REQUEST_TIMEOUT_MS = 20_000

// Read-only QA preview. Never modifies Confirmados state/financial filters,
// Shalom APIs or logistics status. Fetches only when the panel is opened.
export function ManualPendingPreview() {
  const [expanded, setExpanded] = useState(false);
  const [openedId, setOpenedId] = useState<string | null>(null);
  const [orders, setOrders] = useState<ManualPendingRow[]>([]);
  const [nextCursor, setNextCursor] = useState<string | null>(null);
  const [loaded, setLoaded] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [failedCursor, setFailedCursor] = useState<string | null>(null);
  const generation = useRef(0);
  const inFlight = useRef(false);
  const cursorRef = useRef<string | null>(null);

  const load = useCallback(async (reset: boolean, retryCursor?: string | null) => {
    if (inFlight.current) return;
    inFlight.current = true;
    const ticket = ++generation.current;
    const cursor = reset ? null : retryCursor === undefined ? cursorRef.current : retryCursor;
    setBusy(true);
    setError(null);
    const params = new URLSearchParams({ limit: "20" });
    if (cursor) params.set("cursor", cursor);
    // Without a limit a hung request would leave the spinner (and the in-flight guard) on forever.
    const result = await api<unknown>(`/api/orders/logistics/manual-pending?${params.toString()}`,
      { signal: AbortSignal.timeout?.(REQUEST_TIMEOUT_MS) });
    if (ticket !== generation.current) return;
    inFlight.current = false;
    setBusy(false);
    const page = result.ok ? parseManualPendingPage(result.body) : null;
    if (!page) {
      setFailedCursor(cursor);
      setError(result.status === 401 || result.status === 403
        ? "No tienes autorización para consultar estos pedidos."
        : result.status === 0 || result.status === 502 || result.status === 504
          ? "El servidor no respondió a tiempo o no hay conexión. Reintenta en unos segundos."
          : "No se pudo consultar el seguimiento manual.");
      return;
    }
    setOrders((prev) => reset ? page.orders : mergeManualPendingRows(prev, page.orders));
    cursorRef.current = page.next_cursor;
    setNextCursor(page.next_cursor);
    setFailedCursor(null);
    setLoaded(true);
  }, []);

  useEffect(() => () => { generation.current++; }, []);

  // A manual order can be finalized/reopened outside the list. Mark this
  // independent read model stale; reload it only when operator opens it.
  useEffect(() => {
    const invalidate = () => {
      generation.current++;
      inFlight.current = false;
      setBusy(false);
      setLoaded(false);
      setOrders([]);
      setNextCursor(null);
      cursorRef.current = null;
      setError(null);
    };
    window.addEventListener(LOGISTICS_CHANGED_EVENT, invalidate);
    return () => window.removeEventListener(LOGISTICS_CHANGED_EVENT, invalidate);
  }, []);

  // Whenever the manual panel is open and its data was invalidated by a
  // logistics event, refresh automatically; do not require close/reopen.
  // The inFlight guard prevents duplicate requests.
  useEffect(() => {
    if (!expanded || loaded || inFlight.current || busy || error) return;
    const timer = setTimeout(() => void load(true), 0);
    return () => clearTimeout(timer);
  }, [expanded, loaded, busy, error, load]);

  const toggle = () => {
    const willOpen = !expanded;
    setExpanded(willOpen);
    if (!willOpen) setOpenedId(null);
  };

  return (
    <section className="rounded-lg border border-border p-3" aria-label="Seguimientos manuales de otras agencias">
      <div className="flex items-center justify-between gap-2">
        <div className="flex items-center gap-2">
          <Truck className="size-4 text-primary" aria-hidden />
          <div>
            <p className="text-sm font-medium">Seguimientos manuales</p>
            <p className="text-[11px] text-muted-foreground">Olva y otras agencias</p>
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
            <Button type="button" size="sm" variant="outline"
              onClick={() => void load(failedCursor === null, failedCursor)} disabled={busy}>Reintentar</Button>
          </div>}
          {loaded && !error && orders.length === 0 &&
            <p className="text-xs text-muted-foreground">No hay pedidos manuales pendientes.</p>}
          {orders.map((order) => (
            <div key={order.id} className="rounded-md border border-border p-2 text-xs">
              <div className="flex flex-col gap-1 sm:flex-row sm:items-center sm:justify-between">
              <div className="min-w-0">
                <p className="truncate font-medium">{order.customer_name || "Pedido"}</p>
                <p className="truncate text-muted-foreground">{order.manual_agency_name} · {order.product_summary || "Sin detalle"}</p>
              </div>
                <div className="flex items-center gap-2">
                  <span className="shrink-0 rounded-md bg-muted px-2 py-1 text-muted-foreground">
                    {order.manual_tracking_status === "processed" ? "Procesado" :
                      order.manual_tracking_status === "packing" ? "Pendiente" : "Pendiente"}
                  </span>
                  <Button type="button" size="sm" variant="outline"
                    aria-expanded={openedId === order.id}
                    onClick={() => setOpenedId((old) => old === order.id ? null : order.id)}>
                    {openedId === order.id ? "Cerrar detalle" : "Gestionar"}
                  </Button>
                </div>
              </div>
              {openedId === order.id && (
                <div className="mt-3 space-y-3 border-t border-border pt-3">
                  <p className="text-xs font-medium">Seguimiento manual: {order.manual_agency_name}</p>
                  <CarrierOrderSections key={order.id} orderId={order.id} />
                </div>
              )}
            </div>
          ))}
          {loaded && !error && nextCursor && <Button type="button" variant="outline" size="sm"
            disabled={busy} onClick={() => void load(false)}>Ver más pedidos</Button>}
          <p className="text-[11px] text-muted-foreground">
            Los pedidos finalizados no aparecen. Esta vista no altera los filtros de Shalom.
          </p>
        </div>
      )}
    </section>
  );
}
