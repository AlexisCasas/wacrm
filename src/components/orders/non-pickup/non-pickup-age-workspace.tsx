"use client";

// F3-02 «Seguimiento de no recogidos»: the shared D+20 / D+30 tray of Logistics. The existing /logistics-audit/no-pickup screen stays as the
// AUD-10 incident view. Nothing here sends a message or touches payments, stock, resale or Shalom tracking; the server decides every permission.
import { useCallback, useEffect, useRef, useState } from "react";
import { Loader2, RefreshCw } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { PhaseThreeNav } from "@/components/orders/incidents/phase-three-nav";
import { availableNonPickupActions, type ManagedNonPickupStatus, type NonPickupUiAction } from "@/lib/orders/non-pickup/action-options";
import type { NonPickupReadPage, NonPickupRow } from "@/lib/orders/non-pickup/read-service";

type LoadState = "loading" | "ready" | "disabled" | "forbidden" | "error";
interface Assignee { user_id: string; name: string }
interface HistoryEvent {
  version: number; action: string; to_status: string; actor_name: string; actor_area: string; assigned_name: string | null;
  reason: string; created_at: string;
}

const AGE_FILTERS = [
  ["active", "Pendientes"],
  ["review_offer", "Evaluación de oferta (D+20)"],
  ["abandonment_review", "En abandono (D+30)"],
  ["requires_review", "Requiere revisión"],
  ["resolved", "Solucionados / histórico"],
] as const;
const STATUS: Record<string, string> = {
  in_review: "En revisión", offered: "Ofertado", referred: "Derivado", in_return: "En retorno", returned: "Retornado", resolved: "Solucionado",
};
const BUCKET: Record<string, string> = {
  review_offer: "En evaluación de oferta", abandonment_review: "En abandono", requires_review: "Requiere revisión",
};
const ACTION: Record<NonPickupUiAction | "opened", string> = {
  opened: "Caso abierto", mark_offered: "Marcar ofertado", refer: "Derivar a un compañero", start_return: "Iniciar retorno",
  confirm_return: "Confirmar retorno físico", resolve: "Marcar Atendido / Solucionado", reopen: "Reabrir",
};
// Only the situations an operator has to act on are spelled out.
const SITUATION: Record<string, string> = {
  picked_up: "Figura recogido o entregado", cancelled: "Pedido cancelado", closed: "Pedido finalizado o seguimiento detenido",
  guide_changed: "La guía cambió", guide_change_ambiguous: "Guía corregida tras llegar", not_at_destination: "Ya no figura en destino",
  no_reliable_date: "Sin fecha de llegada fiable", delivery_ambiguous: "Entrega dudosa", tracking_attention: "Seguimiento con problemas",
  awaiting_confirmation: "Falta confirmar con Shalom", tracking_unavailable: "Sin seguimiento disponible",
  no_arrival_source: "La agencia no informa fecha de llegada",
};
const CONDITION: Record<string, string> = { intact: "Completo y en buen estado", damaged: "Dañado", incomplete: "Incompleto" };

const FIELD = "h-9 rounded-md border border-input bg-background px-2 text-sm";
const newKey = () => crypto.randomUUID().replace(/-/g, "");
const failureText = (status: number, error: string | undefined) => {
  if (status === 409) return "El caso cambió o la acción no está permitida. Actualiza la bandeja antes de continuar.";
  if (error === "advance_decision_pending") return "El caso sigue abierto: registre primero la decisión sobre el adelanto en «Adelantos».";
  if (error === "supervisor_required") return "Solo un Supervisor puede hacer esta operación.";
  if (error === "logistics_verifier_required") return "El retorno físico lo confirma un operador de Logística.";
  if (status === 403) return "Esta operación no está habilitada o no tienes permiso.";
  if (status === 413) return "El archivo supera el tamaño permitido (8 MB).";
  if (status === 415) return "El comprobante debe ser una imagen o un PDF.";
  return "No se guardó. Revisa el estado e inténtalo nuevamente.";
};

export function NonPickupAgeWorkspace() {
  const [filter, setFilter] = useState("active");
  const [status, setStatus] = useState("");
  const [assignee, setAssignee] = useState("");
  const [carrier, setCarrier] = useState("");
  const [search, setSearch] = useState("");
  const [from, setFrom] = useState("");
  const [to, setTo] = useState("");
  const [state, setState] = useState<LoadState>("loading");
  const [items, setItems] = useState<NonPickupRow[]>([]);
  const [area, setArea] = useState<"logistics" | "supervisor" | "collections">("logistics");
  const [cursor, setCursor] = useState<string | null>(null);
  const [loadingMore, setLoadingMore] = useState(false);
  const [refresh, setRefresh] = useState(0);
  const [assignees, setAssignees] = useState<Assignee[]>([]);

  const [target, setTarget] = useState<NonPickupRow | null>(null);
  const [action, setAction] = useState<NonPickupUiAction | "open">("open");
  const [reason, setReason] = useState("");
  const [colleague, setColleague] = useState("");
  const [file, setFile] = useState<File | null>(null);
  const [condition, setCondition] = useState("intact");
  const [requestKey, setRequestKey] = useState("");
  const [saving, setSaving] = useState(false);
  const [formError, setFormError] = useState<string | null>(null);

  const [historyCase, setHistoryCase] = useState<string | null>(null);
  const [history, setHistory] = useState<HistoryEvent[]>([]);
  const [historyBefore, setHistoryBefore] = useState<number | null>(null);
  const [historyError, setHistoryError] = useState<string | null>(null);

  const sequence = useRef(0);
  const historySequence = useRef(0);

  const load = useCallback(async (after: string | null): Promise<{ kind: "ok"; page: NonPickupReadPage } | { kind: LoadState }> => {
    const params = new URLSearchParams({ filter, limit: "25" });
    const optional = { status, assignee, carrier, q: search.trim(), from, to, cursor: after ?? "" };
    for (const [key, value] of Object.entries(optional)) if (value) params.set(key, value);
    try {
      const response = await fetch(`/api/orders/non-pickup?${params}`, { cache: "no-store" });
      if (response.ok) {
        const page = (await response.json()) as NonPickupReadPage;
        return page && Array.isArray(page.cases) ? { kind: "ok", page } : { kind: "error" };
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
  }, [filter, status, assignee, carrier, search, from, to]);

  useEffect(() => {
    const ticket = ++sequence.current;
    void (async () => {
      setState("loading");
      setItems([]);
      setCursor(null);
      setLoadingMore(false);
      const result = await load(null);
      if (ticket !== sequence.current) return;
      if (result.kind !== "ok") { setState(result.kind); return; }
      setItems(result.page.cases);
      setCursor(result.page.next_cursor);
      setArea(result.page.viewer_area);
      setState("ready");
    })();
    return () => { sequence.current += 1; };
  }, [load, refresh]);

  useEffect(() => {
    let alive = true;
    void (async () => {
      try {
        const response = await fetch("/api/orders/non-pickup/assignees", { cache: "no-store" });
        const body = response.ok ? ((await response.json()) as { assignees?: Assignee[] }) : null;
        if (alive && Array.isArray(body?.assignees)) setAssignees(body.assignees);
      } catch {
        // The tray still works without the colleague list; referring stays disabled.
      }
    })();
    return () => { alive = false; };
  }, []);

  const more = async () => {
    if (!cursor || loadingMore) return;
    const ticket = sequence.current;
    setLoadingMore(true);
    const result = await load(cursor);
    if (ticket !== sequence.current) return;
    setLoadingMore(false);
    if (result.kind !== "ok") { setState("error"); return; }
    setItems(previous => {
      const seen = new Set(previous.map(row => row.row_id));
      return [...previous, ...result.page.cases.filter(row => !seen.has(row.row_id))];
    });
    setCursor(result.page.next_cursor);
  };

  const start = (row: NonPickupRow) => {
    const first = row.case_id ? availableNonPickupActions(row.management_status as ManagedNonPickupStatus, area)[0] : "open";
    if (!first) return;
    setTarget(row);
    setAction(first);
    setReason("");
    setColleague("");
    setFile(null);
    setCondition("intact");
    setFormError(null);
    // One key per attempt of this form: a retry after a network failure is recognised as the same operation.
    setRequestKey(newKey());
  };

  const ready = reason.trim().length > 0 && (action !== "refer" || colleague !== "") && (action !== "confirm_return" || file !== null);

  const loadHistory = async (caseId: string, before: number | null = null) => {
    const ticket = ++historySequence.current;
    setHistoryCase(caseId);
    setHistoryError(null);
    if (before === null) { setHistory([]); setHistoryBefore(null); }
    const query = new URLSearchParams({ limit: "25" });
    if (before !== null) query.set("before_version", String(before));
    try {
      const response = await fetch(`/api/orders/non-pickup/${encodeURIComponent(caseId)}/history?${query}`, { cache: "no-store" });
      const result = response.ok ? ((await response.json()) as { events?: HistoryEvent[]; next_before_version?: number | null }) : null;
      if (ticket !== historySequence.current) return;
      if (!result || !Array.isArray(result.events)) { setHistoryError("No se pudo consultar el historial."); return; }
      const events = result.events;
      setHistory(previous => (before === null ? events : [...previous, ...events]));
      setHistoryBefore(typeof result.next_before_version === "number" ? result.next_before_version : null);
    } catch {
      if (ticket === historySequence.current) setHistoryError("No se pudo consultar el historial.");
    }
  };

  const submit = async () => {
    if (!target || saving || !ready) return;
    setSaving(true);
    setFormError(null);
    const base = `/api/orders/non-pickup/${encodeURIComponent(target.case_id ?? "")}`;
    try {
      let response: Response;
      if (action === "open") {
        response = await fetch("/api/orders/non-pickup/open", {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ order_id: target.order_id, reason: reason.trim() }),
        });
      } else if (action === "confirm_return") {
        const form = new FormData();
        form.set("file", file as File);
        form.set("expected_version", String(target.row_version));
        form.set("request_key", requestKey);
        form.set("reason", reason.trim());
        form.set("condition", condition);
        response = await fetch(`${base}/confirm-return`, { method: "POST", body: form });
      } else {
        response = await fetch(`${base}/actions`, {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            action, expected_version: target.row_version, request_key: requestKey, reason: reason.trim(),
            ...(action === "refer" ? { assignee_user_id: colleague } : {}),
          }),
        });
      }
      if (!response.ok) {
        const body = (await response.json().catch(() => ({}))) as { error?: string };
        setFormError(failureText(response.status, body.error));
        return;
      }
      setTarget(null);
      setRefresh(n => n + 1);
      if (historyCase && historyCase === target.case_id) void loadHistory(historyCase);
    } catch {
      setFormError("No se pudo confirmar la operación. Comprueba la conexión y vuelve a intentarlo.");
    } finally {
      setSaving(false);
    }
  };

  const openReceipt = async (caseId: string) => {
    setHistoryError(null);
    try {
      const response = await fetch(`/api/orders/non-pickup/${encodeURIComponent(caseId)}/receipt`, { cache: "no-store" });
      const body = response.ok ? ((await response.json()) as { url?: string }) : null;
      if (body?.url) window.open(body.url, "_blank", "noopener,noreferrer");
      else setHistoryError("No se pudo abrir la evidencia del retorno.");
    } catch {
      setHistoryError("No se pudo abrir la evidencia del retorno.");
    }
  };

  return (
    <section className="w-full min-w-0 space-y-4" aria-labelledby="non-pickup-age-title">
      <div>
        <h2 id="non-pickup-age-title" className="text-xl font-semibold">Seguimiento de no recogidos</h2>
        <p className="text-sm text-muted-foreground">Días contados desde la primera llegada confirmada a destino (hora de Lima).</p>
      </div>
      <PhaseThreeNav active="tracking" />
      <p className="rounded-lg border border-border bg-muted/40 px-3 py-2 text-sm text-muted-foreground">
        D+20 permite evaluar una oferta y D+30 prioriza la revisión de abandono. Ninguna etiqueta autoriza una reventa, devolución o ajuste de pagos.
        Un caso sale de Pendientes solo al marcarlo Atendido / Solucionado.
      </p>

      <div className="flex flex-wrap items-center gap-2">
        <select aria-label="Filtrar seguimiento" className={FIELD} value={filter} onChange={e => setFilter(e.target.value)}>
          {AGE_FILTERS.map(([value, label]) => <option key={value} value={value}>{label}</option>)}
        </select>
        <select aria-label="Estado de gestión" className={FIELD} value={status} onChange={e => setStatus(e.target.value)}>
          <option value="">Toda la gestión</option>
          <option value="none">Sin caso</option>
          {Object.entries(STATUS).map(([value, label]) => <option key={value} value={value}>{label}</option>)}
        </select>
        <select aria-label="Responsable" className={FIELD} value={assignee} onChange={e => setAssignee(e.target.value)}>
          <option value="">Cualquier responsable</option>
          {assignees.map(person => <option key={person.user_id} value={person.user_id}>{person.name}</option>)}
        </select>
        <select aria-label="Agencia" className={FIELD} value={carrier} onChange={e => setCarrier(e.target.value)}>
          <option value="">Todas las agencias</option>
          <option value="shalom">Shalom</option>
          <option value="other">Olva y otras</option>
        </select>
        <Input aria-label="Buscar por cliente o destino" className="w-56" maxLength={80} placeholder="Cliente o destino"
          value={search} onChange={e => setSearch(e.target.value)} />
        <label className="flex items-center gap-1 text-sm">Llegó desde<input type="date" className={FIELD} value={from} onChange={e => setFrom(e.target.value)} /></label>
        <label className="flex items-center gap-1 text-sm">hasta<input type="date" className={FIELD} value={to} onChange={e => setTo(e.target.value)} /></label>
        <Button type="button" variant="outline" onClick={() => setRefresh(n => n + 1)} aria-label="Actualizar seguimiento">
          <RefreshCw className="mr-2 size-4" aria-hidden="true" /> Actualizar
        </Button>
      </div>

      {state === "loading" && <div role="status" className="flex items-center gap-2 py-8 text-muted-foreground"><Loader2 className="size-5 animate-spin" /> Cargando seguimiento…</div>}
      {state === "disabled" && <p role="status" className="rounded-lg border p-4 text-sm">Esta vista no está habilitada para esta cuenta.</p>}
      {state === "forbidden" && <p role="alert" className="rounded-lg border p-4 text-sm">No tienes permiso para consultar este seguimiento.</p>}
      {state === "error" && <p role="alert" className="rounded-lg border p-4 text-sm">No fue posible consultar el seguimiento. La información no se modificó.</p>}
      {state === "ready" && items.length === 0 && <p role="status" className="rounded-lg border p-4 text-sm text-muted-foreground">No hay casos para este filtro.</p>}

      {state === "ready" && items.length > 0 && (
        <Card>
          <CardContent className="space-y-2 pt-6">
            <p className="text-xs text-muted-foreground">Se muestran {items.length} registros cargados; no es un total global.</p>
            <div className="overflow-x-auto">
              <table className="w-full min-w-[900px] text-left text-sm">
                <thead>
                  <tr className="border-b text-muted-foreground">
                    <th className="p-2">Pedido</th><th className="p-2">Destino</th><th className="p-2">Llegada</th>
                    <th className="p-2">Evaluación</th><th className="p-2">Gestión</th><th className="p-2">Acciones</th>
                  </tr>
                </thead>
                <tbody>
                  {items.map(row => (
                    <tr key={row.row_id} className="border-b align-top last:border-0">
                      <td className="p-2">
                        <p className="font-medium">{row.customer_name ?? "Sin nombre"}</p>
                        <p className="text-xs text-muted-foreground">{row.product}</p>
                      </td>
                      <td className="p-2">
                        <p>{row.destination}</p>
                        <p className="text-xs text-muted-foreground">{row.carrier === "shalom" ? `Shalom ${row.guide_masked ?? ""}` : "Olva / otra"}</p>
                      </td>
                      <td className="p-2">
                        <p>{row.arrival_date ?? (row.case_id && row.age_bucket === "not_applicable" ? "Retorno por anulación" : "Por verificar")}</p>
                        {row.days_since_arrival !== null && <p className="text-xs text-muted-foreground">{row.days_since_arrival} días</p>}
                      </td>
                      <td className="p-2">
                        <p>{BUCKET[row.age_bucket] ?? "—"}</p>
                        {SITUATION[row.situation] && <p className="text-xs text-amber-600">{SITUATION[row.situation]}</p>}
                      </td>
                      <td className="p-2">
                        <p>{row.management_status ? STATUS[row.management_status] : "Sin caso"}</p>
                        {row.assigned_name && <p className="text-xs text-muted-foreground">A cargo: {row.assigned_name}</p>}
                      </td>
                      <td className="space-x-2 whitespace-nowrap p-2">
                        {row.case_id
                          ? availableNonPickupActions(row.management_status as ManagedNonPickupStatus, area).length > 0 &&
                            <Button size="sm" type="button" variant="outline" onClick={() => start(row)}>Gestionar</Button>
                          : ["review_offer", "abandonment_review"].includes(row.age_bucket) &&
                            <Button size="sm" type="button" variant="outline" onClick={() => start(row)}>Abrir caso</Button>}
                        {row.case_id && <Button size="sm" type="button" variant="ghost" onClick={() => void loadHistory(row.case_id!)}>Historial</Button>}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </CardContent>
        </Card>
      )}
      {state === "ready" && cursor && <Button type="button" variant="outline" disabled={loadingMore} onClick={() => void more()}>{loadingMore ? "Cargando…" : "Ver más"}</Button>}

      {target && (
        <section aria-label="Gestionar caso" className="space-y-3 rounded-xl border p-4">
          <div className="flex items-center justify-between gap-2">
            <h3 className="font-semibold">{target.case_id ? "Registrar gestión" : "Abrir caso de seguimiento"} · {target.customer_name}</h3>
            <Button type="button" variant="ghost" size="sm" disabled={saving} onClick={() => setTarget(null)}>Cerrar</Button>
          </div>
          <p className="text-sm text-muted-foreground">Se registra el seguimiento. No cancela, cobra, devuelve, reserva ni envía mensajes.</p>
          {target.case_id && (
            <select aria-label="Acción de seguimiento" className={FIELD} value={action} disabled={saving}
              onChange={e => { setAction(e.target.value as NonPickupUiAction); setRequestKey(newKey()); setFormError(null); }}>
              {availableNonPickupActions(target.management_status as ManagedNonPickupStatus, area).map(option => (
                <option key={option} value={option}>{ACTION[option]}</option>
              ))}
            </select>
          )}
          {action === "refer" && (
            <select aria-label="Compañero" className={FIELD} value={colleague} disabled={saving} onChange={e => setColleague(e.target.value)}>
              <option value="">Elige a quién derivar</option>
              {assignees.map(person => <option key={person.user_id} value={person.user_id}>{person.name}</option>)}
            </select>
          )}
          {action === "confirm_return" && (
            <div className="flex flex-wrap items-center gap-2">
              <input aria-label="Evidencia del retorno" type="file" accept="image/jpeg,image/png,image/webp,application/pdf" disabled={saving}
                onChange={e => { setFile(e.target.files?.[0] ?? null); setRequestKey(newKey()); }} />
              <select aria-label="Estado del paquete" className={FIELD} value={condition} disabled={saving} onChange={e => setCondition(e.target.value)}>
                {Object.entries(CONDITION).map(([value, label]) => <option key={value} value={value}>{label}</option>)}
              </select>
              <p className="w-full text-xs text-muted-foreground">Recibir el paquete no lo deja disponible para la venta.</p>
            </div>
          )}
          <Input aria-label="Motivo" placeholder="Motivo obligatorio (máximo 500 caracteres)" maxLength={500} value={reason}
            disabled={saving} onChange={e => setReason(e.target.value)} />
          {formError && <p role="alert" className="text-sm text-destructive">{formError}</p>}
          <Button type="button" disabled={saving || !ready} onClick={() => void submit()}>{saving ? "Registrando…" : "Confirmar"}</Button>
        </section>
      )}

      {historyCase && (
        <section aria-label="Historial del caso" className="space-y-3 rounded-xl border p-4">
          <div className="flex items-center justify-between gap-2">
            <h3 className="font-semibold">Historial de gestión</h3>
            <Button type="button" variant="ghost" size="sm" onClick={() => { historySequence.current += 1; setHistoryCase(null); }}>Cerrar</Button>
          </div>
          {historyError && <p role="alert" className="text-sm text-destructive">{historyError}</p>}
          <ol className="space-y-2">
            {history.map(event => (
              <li key={event.version} className="rounded-md border px-3 py-2 text-sm">
                <p className="font-medium">{ACTION[event.action as NonPickupUiAction] ?? event.action} · {STATUS[event.to_status] ?? event.to_status}</p>
                <p className="text-muted-foreground">
                  {event.actor_name} ({event.actor_area === "supervisor" ? "Supervisor" : event.actor_area === "collections" ? "Cobranza" : "Logística"}) · {new Date(event.created_at).toLocaleString("es-PE", { timeZone: "America/Lima" })}
                </p>
                {event.assigned_name && <p className="text-muted-foreground">Derivado a: {event.assigned_name}</p>}
                <p className="whitespace-pre-wrap break-words">{event.reason}</p>
                {event.action === "confirm_return" && <Button size="sm" variant="outline" type="button" onClick={() => void openReceipt(historyCase)}>Ver evidencia</Button>}
              </li>
            ))}
          </ol>
          {historyBefore !== null && <Button size="sm" variant="outline" type="button" onClick={() => void loadHistory(historyCase, historyBefore)}>Historial anterior</Button>}
        </section>
      )}
    </section>
  );
}
