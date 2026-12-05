"use client";

// F3-NR-04: isolated READ ONLY age view. Not linked from the existing menu.
// The existing /logistics-audit/no-pickup remains the AUD-10 incident screen.
// No mutations, payments, messages, reservations, recovery or status changes.
import { useCallback, useEffect, useRef, useState } from "react";
import { Loader2, RefreshCw } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { availableNonPickupActions, type SafeNonPickupAction } from "@/lib/orders/non-pickup/action-options";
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
  case_id: string | null;
  row_version: number | null;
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
  const [historyCase, setHistoryCase] = useState<string | null>(null);
  const [actionCase, setActionCase] = useState<AgeCase | null>(null);
  const [openingCase, setOpeningCase] = useState<AgeCase | null>(null);
  const [openReason, setOpenReason] = useState("");
  const [openError, setOpenError] = useState<string | null>(null);
  const [opening, setOpening] = useState(false);
  const [action, setAction] = useState<SafeNonPickupAction>("mark_offered");
  const [reason, setReason] = useState("");
  const [actionError, setActionError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const [history, setHistory] = useState<Array<{ version: number; action: string; to_status: string; actor_area: string; reason: string; created_at: string }>>([]);
  const [historyError, setHistoryError] = useState<string | null>(null);
  const [historyLoading, setHistoryLoading] = useState(false);
  const [historyBefore, setHistoryBefore] = useState<number | null>(null);
  const historySequence = useRef(0);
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

  const loadHistory = async (caseId: string, before: number | null = null) => {
    const ticket = ++historySequence.current;
    setHistoryCase(caseId);
    setHistoryLoading(true);
    setHistoryError(null);
    if (before === null) { setHistory([]); setHistoryBefore(null); }
    const query = new URLSearchParams({ limit: "25" });
    if (before !== null) query.set("before_version", String(before));
    try {
      const response = await fetch(`/api/orders/non-pickup/${encodeURIComponent(caseId)}/history?${query}`, { cache: "no-store" });
      if (ticket !== historySequence.current) return;
      if (!response.ok) { setHistoryError("No se pudo consultar el historial."); return; }
      const result = await response.json() as { events?: typeof history; next_before_version?: number | null };
      if (!Array.isArray(result.events)) { setHistoryError("Historial no disponible."); return; }
      setHistory(previous => before === null ? result.events ?? [] : [...previous, ...(result.events ?? [])]);
      setHistoryBefore(typeof result.next_before_version === "number" ? result.next_before_version : null);
    } catch {
      if (ticket === historySequence.current) setHistoryError("No se pudo consultar el historial.");
    } finally {
      if (ticket === historySequence.current) setHistoryLoading(false);
    }
  };

  const startOpenCase = (item: AgeCase) => {
    if (item.case_id || item.management_status !== null ||
        !["review_offer", "abandonment_review"].includes(item.age_bucket)) return;
    setOpeningCase(item);
    setOpenReason("");
    setOpenError(null);
  };

  const submitOpenCase = async () => {
    if (!openingCase || opening || !openReason.trim() || openReason.trim().length > 500) return;
    setOpening(true);
    setOpenError(null);
    try {
      const response = await fetch("/api/orders/non-pickup/open", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ order_id: openingCase.order_id, reason: openReason.trim() }),
      });
      if (!response.ok) {
        setOpenError(response.status === 409
          ? "El pedido ya no cumple los requisitos o tiene una gestión pendiente. Actualiza la bandeja."
          : response.status === 403 ? "Esta operación no está habilitada o no tienes permiso."
          : "No fue posible abrir el caso. No se modificó el pedido.");
        return;
      }
      setOpeningCase(null);
      setOpenReason("");
      setRefresh(n => n + 1);
    } catch {
      setOpenError("No se pudo confirmar la apertura. Actualiza antes de intentarlo nuevamente.");
    } finally {
      setOpening(false);
    }
  };

  const openAction = (item: AgeCase) => {
    const available = availableNonPickupActions(item.management_status);
    if (!item.case_id || !item.row_version || available.length === 0) return;
    setActionCase(item);
    setAction(available[0]);
    setReason("");
    setActionError(null);
  };

  const submitAction = async () => {
    if (!actionCase?.case_id || !actionCase.row_version || saving) return;
    if (!availableNonPickupActions(actionCase.management_status).includes(action)) return;
    const trimmed = reason.trim();
    if (trimmed.length < 1 || trimmed.length > 500) {
      setActionError("Indica un motivo de 1 a 500 caracteres.");
      return;
    }
    setSaving(true);
    setActionError(null);
    try {
      const response = await fetch(`/api/orders/non-pickup/${encodeURIComponent(actionCase.case_id)}/actions`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          action, expected_version: actionCase.row_version,
          request_key: crypto.randomUUID().replace(/-/g, ""),
          reason: trimmed,
        }),
      });
      if (!response.ok) {
        setActionError(response.status === 409
          ? "El caso cambió o la acción no está permitida. Actualiza la bandeja antes de continuar."
          : response.status === 403 ? "Esta operación no está habilitada o no tienes permiso."
          : "No se guardó la gestión. Revisa el estado e inténtalo nuevamente.");
        return;
      }
      setActionCase(null);
      setReason("");
      setRefresh(n => n + 1);
      // Read history again after the database accepts the transition.
      if (historyCase === actionCase.case_id) void loadHistory(actionCase.case_id);
    } catch {
      setActionError("No se pudo registrar la gestión. Comprueba la conexión.");
    } finally {
      setSaving(false);
    }
  };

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
                <thead><tr className="border-b text-muted-foreground"><th className="p-2">Pedido</th><th className="p-2">Llegada</th><th className="p-2">Días</th><th className="p-2">Evaluación</th><th className="p-2">Gestión</th><th className="p-2">Historial</th><th className="p-2">Acciones</th></tr></thead>
                <tbody>
                  {items.map(item => (
                    <tr key={item.order_id} className="border-b last:border-0">
                      <td className="p-2 font-mono text-xs" title={item.order_id}>{item.order_id.slice(0, 8)}</td>
                      <td className="p-2">{item.arrival_date ?? "Por verificar"}</td>
                      <td className="p-2">{item.days_since_arrival ?? "—"}</td>
                      <td className="p-2">{item.age_bucket === "review_offer" ? "Evaluar oferta" : item.age_bucket === "abandonment_review" ? "En abandono" : "Revisar fecha"}</td>
                      <td className="p-2">{item.management_status ? MANAGEMENT[item.management_status] : "Sin gestión"}</td>
                      <td className="p-2">{item.case_id ? <Button size="sm" type="button" variant="outline" onClick={() => void loadHistory(item.case_id!)}>Ver historial</Button> : <span className="text-muted-foreground">Sin caso</span>}</td>
                      <td className="p-2">{item.case_id && item.row_version && availableNonPickupActions(item.management_status).length
                        ? <Button size="sm" type="button" variant="outline" onClick={() => openAction(item)}>Gestionar</Button>
                        : !item.case_id && item.management_status === null && ["review_offer", "abandonment_review"].includes(item.age_bucket)
                          ? <Button size="sm" type="button" variant="outline" onClick={() => startOpenCase(item)}>Abrir caso</Button>
                          : <span className="text-muted-foreground">—</span>}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </CardContent>
        </Card>
      )}
      {state === "ready" && cursor && <Button type="button" variant="outline" disabled={loadingMore} onClick={() => void more()}>{loadingMore ? "Cargando…" : "Ver más"}</Button>}
      {openingCase && (
        <section aria-label="Abrir caso" className="space-y-3 rounded-xl border p-4">
          <div className="flex items-center justify-between gap-2">
            <h3 className="font-semibold">Abrir caso de seguimiento</h3>
            <Button type="button" variant="ghost" size="sm" disabled={opening} onClick={() => setOpeningCase(null)}>Cerrar</Button>
          </div>
          <p className="text-sm text-muted-foreground">Pedido: {openingCase.order_id.slice(0, 8)}. El servidor comprobará la llegada acreditada y la situación actual. Esta acción no cancela, cobra, reserva ni envía mensajes.</p>
          <Input aria-label="Motivo de apertura" value={openReason} maxLength={500}
            onChange={event => setOpenReason(event.target.value)}
            placeholder="Motivo obligatorio de apertura" disabled={opening} />
          {openError && <p role="alert" className="text-sm text-destructive">{openError}</p>}
          <Button type="button" disabled={opening || !openReason.trim()} onClick={() => void submitOpenCase()}>
            {opening ? "Abriendo…" : "Confirmar apertura"}
          </Button>
        </section>
      )}
      {actionCase && (
        <section aria-label="Gestionar caso" className="space-y-3 rounded-xl border p-4">
          <div className="flex items-center justify-between">
            <h3 className="font-semibold">Registrar gestión manual</h3>
            <Button type="button" variant="ghost" size="sm" disabled={saving} onClick={() => setActionCase(null)}>Cerrar</Button>
          </div>
          <p className="text-sm text-muted-foreground">Pedido: {actionCase.order_id.slice(0, 8)}. Esta operación registra el seguimiento; no envía WhatsApp ni modifica cobros, inventario o Shalom.</p>
          <Select value={action} onValueChange={value => setAction(value as SafeNonPickupAction)} disabled={saving}>
            <SelectTrigger aria-label="Acción de seguimiento" className="w-full sm:w-80"><SelectValue /></SelectTrigger>
            <SelectContent>
              {availableNonPickupActions(actionCase.management_status).map(option => (
                <SelectItem key={option} value={option}>{{
                  mark_offered: "Marcar ofertado", refer: "Derivar caso",
                  start_return: "Iniciar retorno", resolve: "Marcar solucionado",
                }[option]}</SelectItem>
              ))}
            </SelectContent>
          </Select>
          <Input aria-label="Motivo de la gestión" placeholder="Motivo obligatorio (máximo 500 caracteres)"
            value={reason} onChange={event => setReason(event.target.value)} maxLength={500} disabled={saving} />
          {actionError && <p role="alert" className="text-sm text-destructive">{actionError}</p>}
          <Button type="button" onClick={() => void submitAction()} disabled={saving || !reason.trim()}>
            {saving ? "Registrando…" : "Registrar gestión"}
          </Button>
        </section>
      )}
      {historyCase && (
        <section aria-label="Historial del caso" className="space-y-3 rounded-xl border p-4">
          <div className="flex items-center justify-between gap-2">
            <h3 className="font-semibold">Historial de gestión</h3>
            <Button type="button" variant="ghost" size="sm" onClick={() => { historySequence.current += 1; setHistoryCase(null); setHistory([]); setHistoryBefore(null); }}>Cerrar</Button>
          </div>
          {historyLoading && <p role="status" className="text-sm">Consultando historial…</p>}
          {historyError && <p role="alert" className="text-sm text-destructive">{historyError}</p>}
          {!historyLoading && !historyError && history.length === 0 && <p className="text-sm text-muted-foreground">Sin movimientos registrados.</p>}
          <ol className="space-y-2">
            {history.map(event => (
              <li key={event.version} className="rounded-md border px-3 py-2 text-sm">
                <p className="font-medium">{event.action} · {event.to_status}</p>
                <p className="text-muted-foreground">{event.actor_area} · {event.created_at}</p>
                <p className="whitespace-pre-wrap break-words">{event.reason}</p>
              </li>
            ))}
          </ol>
          {historyBefore !== null && <Button size="sm" variant="outline" type="button" disabled={historyLoading} onClick={() => void loadHistory(historyCase, historyBefore)}>Historial anterior</Button>}
        </section>
      )}
    </section>
  );
}
