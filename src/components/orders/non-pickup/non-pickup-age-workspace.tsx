"use client";

// F3-NR-04: isolated READ ONLY age view. Not linked from the existing menu.
// The existing /logistics-audit/no-pickup remains the AUD-10 incident screen.
// No mutations, payments, messages, reservations, recovery or status changes.
import { useCallback, useEffect, useRef, useState } from "react";
import { Loader2, RefreshCw } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { PhaseThreeNav } from "@/components/orders/incidents/phase-three-nav";

type AgeFilter = "active" | "review_offer" | "abandonment_review" | "resolved" | "requires_review";
type LoadState = "loading" | "ready" | "disabled" | "forbidden" | "error";
type ManagementStatus = "in_review" | "offered" | "referred" | "in_return" | "returned" | "resolved" | null;
interface AgeCase {
  order_id: string;
  arrival_date: string | null;
  date_basis: string | null;
  outcome: string;
  age_bucket: string;
  days_since_arrival: number | null;
  management_status: ManagementStatus;
}
interface AgePage {
  cases: AgeCase[];
  next_cursor: string | null;
}
const FILTERS: ReadonlyArray<{ value: AgeFilter; label: string }> = [
  { value: "active", label: "Pendientes" },
  { value: "review_offer", label: "Evaluación de oferta (D+20)" },
  { value: "abandonment_review", label: "En abandono (D+30)" },
  { value: "resolved", label: "Solucionados / histórico" },
  { value: "requires_review", label: "Fecha por verificar" },
];
const MANAGEMENT: Record<Exclude<ManagementStatus, null>, string> = {
  in_review: "En revisión",
  offered: "Ofertado",
  referred: "Derivado",
  in_return: "En retorno",
  returned: "Retornado",
  resolved: "Solucionado",
};

export function NonPickupAgeWorkspace() {
  const [filter, setFilter] = useState<AgeFilter>("active");
  const [state, setState] = useState<LoadState>("loading");
  const [items, setItems] = useState<AgeCase[]>([]);
  const [cursor, setCursor] = useState<string | null>(null);
  const [refresh, setRefresh] = useState(0);
  const [loadingMore, setLoadingMore] = useState(false);
  const sequence = useRef(0);

  const load = useCallback(async (after: string | null): Promise<{ kind: "ok"; page: AgePage } | { kind: LoadState }> => {
    const params = new URLSearchParams({ filter, limit: "25" });
    if (after) params.set("cursor", after);
    try {
      const response = await fetch(`/api/orders/non-pickup?${params}`, { cache: "no-store" });
      if (response.ok) {
        const page = (await response.json()) as AgePage;
        if (!page || !Array.isArray(page.cases) || (page.next_cursor !== null && typeof page.next_cursor !== "string")) {
          return { kind: "error" };
        }
        return { kind: "ok", page };
      }
      if (response.status === 401) return { kind: "forbidden" };
      if (response.status === 403) {
        const body = (await response.json().catch(() => ({}))) as { error?: string };
        return { kind: body.error === "feature_disabled" ? "disabled" : "forbidden" };
      }
      return { kind: "error" };
    } catch {
      return { kind: "error" };
    }
  }, [filter]);

  useEffect(() => {
    const ticket = ++sequence.current;
    void (async () => {
      setState("loading");
      setItems([]);
      setCursor(null);
      setLoadingMore(false);
      const result = await load(null);
      if (ticket !== sequence.current) return;
      if (result.kind === "ok") {
        setItems(result.page.cases);
        setCursor(result.page.next_cursor);
        setState("ready");
      } else {
        setState(result.kind);
      }
    })();
    return () => { sequence.current += 1; };
  }, [load, refresh]);

  const more = async () => {
    if (!cursor || loadingMore) return;
    const ticket = sequence.current;
    setLoadingMore(true);
    const result = await load(cursor);
    if (ticket !== sequence.current) return;
    setLoadingMore(false);
    if (result.kind !== "ok") {
      setState("error");
      return;
    }
    setItems(previous => {
      const seen = new Set(previous.map(row => row.order_id));
      return [...previous, ...result.page.cases.filter(row => !seen.has(row.order_id))];
    });
    setCursor(result.page.next_cursor);
  };

  return (
    <section className="w-full min-w-0 space-y-4" aria-labelledby="non-pickup-age-title">
      <div>
        <h2 id="non-pickup-age-title" className="text-xl font-semibold">Seguimiento de no recogidos</h2>
        <p className="text-sm text-muted-foreground">Evaluación operativa desde la primera llegada confirmada a destino. Vista de solo lectura.</p>
      </div>
      <PhaseThreeNav active="no-pickup" />
      <p className="rounded-lg border border-border bg-muted/40 px-3 py-2 text-sm text-muted-foreground">
        D+20 permite evaluar una oferta y D+30 prioriza la revisión de abandono.
        Ninguna etiqueta autoriza una reventa, devolución o ajuste de pagos.
      </p>
      <div className="flex flex-wrap items-center gap-2">
        <Select value={filter} onValueChange={value => setFilter(value as AgeFilter)}>
          <SelectTrigger aria-label="Filtrar seguimiento" className="w-full sm:w-72">
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {FILTERS.map(item => <SelectItem key={item.value} value={item.value}>{item.label}</SelectItem>)}
          </SelectContent>
        </Select>
        <Button type="button" variant="outline" onClick={() => setRefresh(n => n + 1)} aria-label="Actualizar seguimiento">
          <RefreshCw className="mr-2 size-4" aria-hidden="true" /> Actualizar
        </Button>
      </div>
      {state === "loading" && <div role="status" className="flex items-center gap-2 py-8 text-muted-foreground"><Loader2 className="size-5 animate-spin" /> Cargando seguimiento…</div>}
      {state === "disabled" && <p role="status" className="rounded-lg border p-4 text-sm">La nueva vista no está habilitada para esta cuenta.</p>}
      {state === "forbidden" && <p role="alert" className="rounded-lg border p-4 text-sm">No tienes permiso para consultar este seguimiento.</p>}
      {state === "error" && <p role="alert" className="rounded-lg border p-4 text-sm">No fue posible consultar el seguimiento. La información no se modificó.</p>}
      {state === "ready" && items.length === 0 && <p role="status" className="rounded-lg border p-4 text-sm text-muted-foreground">No hay casos para este filtro.</p>}
      {state === "ready" && items.length > 0 && (
        <Card>
          <CardContent className="space-y-2 pt-6">
            <p className="text-xs text-muted-foreground">Se muestran {items.length} registros cargados; no es un total global.</p>
            <div className="overflow-x-auto">
              <table className="w-full min-w-[690px] text-left text-sm">
                <thead><tr className="border-b text-muted-foreground"><th className="p-2">Pedido</th><th className="p-2">Llegada</th><th className="p-2">Días</th><th className="p-2">Evaluación</th><th className="p-2">Gestión</th></tr></thead>
                <tbody>
                  {items.map(item => (
                    <tr key={item.order_id} className="border-b last:border-0">
                      <td className="p-2 font-mono text-xs" title={item.order_id}>{item.order_id.slice(0, 8)}</td>
                      <td className="p-2">{item.arrival_date ?? "Por verificar"}</td>
                      <td className="p-2">{item.days_since_arrival ?? "—"}</td>
                      <td className="p-2">{item.age_bucket === "review_offer" ? "Evaluar oferta" : item.age_bucket === "abandonment_review" ? "En abandono" : "Revisar fecha"}</td>
                      <td className="p-2">{item.management_status ? MANAGEMENT[item.management_status] : "Sin gestión"}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </CardContent>
        </Card>
      )}
      {state === "ready" && cursor && <Button type="button" variant="outline" disabled={loadingMore} onClick={() => void more()}>{loadingMore ? "Cargando…" : "Ver más"}</Button>}
    </section>
  );
}
