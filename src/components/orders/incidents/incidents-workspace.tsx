"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { useLocale, useTranslations } from "next-intl";
import { Loader2, RefreshCw, Search, ShieldAlert } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import type { IncidentAssignee, IncidentList, IncidentListItem } from "@/lib/orders/incidents/inbox-types";
import { INCIDENT_PRIORITIES, INCIDENT_STATUSES, INCIDENT_TYPE_CODES } from "@/lib/orders/incidents/types";

import { IncidentDrawer } from "./incident-drawer";
import { PhaseThreeNav } from "./phase-three-nav";
import { PRIORITY_TONE, STATUS_TONE, limaDateTime, shortReference } from "./format";

// "Auditoría logística" inbox (F3-01C). It only shows what the server returns: filtering, paging and every rule live there and in the database.
// It does not depend on the detectors: incidents opened by people or by a past run look the same.

const ALL = "__all__";
type LoadState = "loading" | "ready" | "disabled" | "forbidden" | "error";
interface Filters {
  status: string;
  type: string;
  priority: string;
  assignee: string;
  q: string;
}
const NO_FILTERS: Filters = { status: ALL, type: ALL, priority: ALL, assignee: ALL, q: "" };

export function IncidentsWorkspace({ initialType }: { initialType?: "AUD-10" } = {}) {
  const t = useTranslations("LogisticsIncidents");
  const locale = useLocale();
  const noPickupView = initialType === "AUD-10";
  const [filters, setFilters] = useState<Filters>(() => initialType ? { ...NO_FILTERS, type: initialType } : NO_FILTERS);
  const [searchInput, setSearchInput] = useState("");
  const [incidents, setIncidents] = useState<IncidentListItem[]>([]);
  const [cursor, setCursor] = useState<string | null>(null);
  const [state, setState] = useState<LoadState>("loading");
  const [badSearch, setBadSearch] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [assignees, setAssignees] = useState<IncidentAssignee[]>([]);
  const [selected, setSelected] = useState<string | null>(null);
  const [reload, setReload] = useState(0);
  const [lastLoadedAt, setLastLoadedAt] = useState<Date | null>(null);
  const sequence = useRef(0);

  const fetchPage = useCallback(
    async (after: string | null) => {
      const params = new URLSearchParams();
      for (const key of ["status", "type", "priority", "assignee"] as const) if (filters[key] !== ALL) params.set(key, filters[key]);
      if (filters.q) params.set("q", filters.q);
      if (after) params.set("cursor", after);
      try {
        const res = await fetch(`/api/orders/incidents?${params.toString()}`, { cache: "no-store" });
        if (res.ok) return { kind: "ok" as const, body: (await res.json()) as IncidentList };
        const body = (await res.json().catch(() => ({}))) as { error?: string };
        if (body.error === "invalid_search") return { kind: "invalid_search" as const };
        if (res.status === 403) return { kind: body.error === "feature_disabled" ? ("disabled" as const) : ("forbidden" as const) };
        return { kind: res.status === 401 ? ("forbidden" as const) : ("error" as const) };
      } catch {
        return { kind: "error" as const };
      }
    },
    [filters],
  );

  // First page on every filter change or reload. A slower, older answer is ignored.
  useEffect(() => {
    const seq = ++sequence.current;
    void (async () => {
      setState("loading");
      setBadSearch(false);
      setLoadingMore(false);
      const result = await fetchPage(null);
      if (seq !== sequence.current) return;
      if (result.kind === "ok") {
        setIncidents(result.body.incidents);
        setCursor(result.body.next_cursor);
        setLastLoadedAt(new Date());
        setState("ready");
        return;
      }
      setIncidents([]);
      setCursor(null);
      if (result.kind === "invalid_search") {
        setBadSearch(true);
        setState("ready");
      } else setState(result.kind);
    })();
  }, [fetchPage, reload]);

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        const res = await fetch("/api/orders/incidents/assignees", { cache: "no-store" });
        if (!res.ok) return;
        const body = (await res.json()) as { assignees?: IncidentAssignee[] };
        if (!cancelled) setAssignees(body.assignees ?? []);
      } catch {
        /* the filter simply offers "mine" and "unassigned" */
      }
    })();
    return () => {
      cancelled = true;
    };
  }, []);

  const loadMore = async () => {
    if (!cursor || loadingMore) return;
    const seq = sequence.current;
    setLoadingMore(true);
    const result = await fetchPage(cursor);
    if (seq !== sequence.current) return;
    setLoadingMore(false);
    if (result.kind !== "ok") return setState("error");
    setIncidents((previous) => {
      const seen = new Set(previous.map((i) => i.id));
      return [...previous, ...result.body.incidents.filter((i) => !seen.has(i.id))];
    });
    setCursor(result.body.next_cursor);
  };

  const set = (key: keyof Filters) => (value: string | null) => value && setFilters((f) => ({ ...f, [key]: value }));
  const filtering = JSON.stringify(filters) !== JSON.stringify(noPickupView ? { ...NO_FILTERS, type: 'AUD-10' } : NO_FILTERS);
  // These counts describe only the records loaded from the current filter/page; they are not global KPIs.
  const visibleHigh = incidents.filter((i) => i.priority === "high").length;
  const visibleUnassigned = incidents.filter((i) => !i.assignee_user_id).length;
  const visibleInProgress = incidents.filter((i) => i.status === "in_progress").length;
  const typeLabel = (code: string) => t(`typeNames.${code}`);
  const shalomLabel = (value: string | null | undefined) => value && ["registered", "at_origin", "in_transit", "at_destination", "delivered"].includes(value) ? t(`shalomStates.${value}`) : t("noShalomState");
  // Age of an INCIDENT at the last successful load, not time spent at a Shalom agency.
  // Use a timestamp captured in the fetch effect; never read the clock during render.
  const incidentAgeDays = (value: string) => {
    const detectedAt = new Date(value).getTime();
    const asOf = lastLoadedAt?.getTime() ?? detectedAt;
    return Math.max(0, Math.floor((asOf - detectedAt) / 86400000));
  };
  const assigneeLabel = (value: string) =>
    value === ALL ? t("allAssignees") : value === "me" ? t("mine") : value === "none" ? t("unassigned") : (assignees.find((a) => a.user_id === value)?.name ?? value);

  const filter = (key: keyof Filters, label: string, options: Array<[string, string]>, current: string) => (
    <Select value={filters[key]} onValueChange={set(key)}>
      <SelectTrigger aria-label={label} className="h-10 w-full rounded-lg sm:w-48">
        <SelectValue>{current}</SelectValue>
      </SelectTrigger>
      <SelectContent>
        {options.map(([value, text]) => (
          <SelectItem key={value} value={value}>
            {text}
          </SelectItem>
        ))}
      </SelectContent>
    </Select>
  );

  return (
    <section className="w-full min-w-0 max-w-full space-y-4" aria-labelledby="incidents-title">
      <div className="flex items-center gap-3">
        <span className="flex size-10 shrink-0 items-center justify-center rounded-lg bg-primary/10 text-primary" aria-hidden>
          <ShieldAlert className="size-5" />
        </span>
        <div className="min-w-0 flex-1">
          <h2 id="incidents-title" className="text-xl font-semibold leading-tight text-foreground">{t(noPickupView ? "noPickupTitle" : "title")}</h2>
          <p className="text-sm text-muted-foreground">{t(noPickupView ? "noPickupSubtitle" : "subtitle")}</p>
        </div>
      </div>
      <PhaseThreeNav active={noPickupView ? "no-pickup" : "incidents"} />

      {state === "ready" && (
        <section aria-label={t("summaryTitle")} className="space-y-2">
          <div className="grid grid-cols-2 gap-2 xl:grid-cols-4">
            {[
              [t("metricVisible"), incidents.length],
              [t("metricHigh"), visibleHigh],
              [t("metricUnassigned"), visibleUnassigned],
              [t("metricInProgress"), visibleInProgress],
            ].map(([label, value]) => (
              <div key={label} className="rounded-xl border border-border bg-card px-4 py-3">
                <p className="text-xs text-muted-foreground">{label}</p>
                <p className="mt-1 text-2xl font-semibold tabular-nums">{value}</p>
              </div>
            ))}
          </div>
          <div className="flex flex-wrap items-center justify-between gap-2 text-xs text-muted-foreground">
            <span>{t("summaryScope")}</span>
            <div className="flex items-center gap-2">
              {lastLoadedAt && <span>{t("lastLoaded", { time: limaDateTime(lastLoadedAt.toISOString(), locale) })}</span>}
              <Button type="button" size="sm" variant="outline" onClick={() => setReload((n) => n + 1)}>
                <RefreshCw className="mr-1 size-3.5" aria-hidden />
                {t("refresh")}
              </Button>
            </div>
          </div>
        </section>
      )}

      {state !== "disabled" && state !== "forbidden" && (
        <div className="flex flex-col gap-2 lg:flex-row lg:flex-wrap lg:items-center">
          <form
            className="flex min-w-56 flex-1 gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              setFilters((f) => ({ ...f, q: searchInput.trim() }));
            }}
          >
            <Input value={searchInput} onChange={(e) => setSearchInput(e.target.value)} maxLength={36} aria-label={t("searchLabel")} placeholder={t("searchPlaceholder")} className="h-10 rounded-lg" />
            <Button type="submit" variant="outline" className="h-10" aria-label={t("search")}>
              <Search className="size-4" aria-hidden />
            </Button>
          </form>
          {filter("status", t("statusFilter"), [[ALL, t("allStatuses")], ...INCIDENT_STATUSES.map((s): [string, string] => [s, t(`status.${s}`)])], filters.status === ALL ? t("allStatuses") : t(`status.${filters.status}`))}
          {!noPickupView && filter("type", t("typeFilter"), [[ALL, t("allTypes")], ...INCIDENT_TYPE_CODES.map((c): [string, string] => [c, typeLabel(c)])], filters.type === ALL ? t("allTypes") : typeLabel(filters.type))}
          {filter("priority", t("priorityFilter"), [[ALL, t("allPriorities")], ...INCIDENT_PRIORITIES.map((p): [string, string] => [p, t(`priority.${p}`)])], filters.priority === ALL ? t("allPriorities") : t(`priority.${filters.priority}`))}
          {filter("assignee", t("assigneeFilter"), [[ALL, t("allAssignees")], ["me", t("mine")], ["none", t("unassigned")], ...assignees.map((a): [string, string] => [a.user_id, a.name])], assigneeLabel(filters.assignee))}
          <Button
            type="button"
            variant="ghost"
            size="sm"
            disabled={!filtering && !searchInput}
            onClick={() => {
              setSearchInput("");
              setFilters(noPickupView ? { ...NO_FILTERS, type: "AUD-10" } : NO_FILTERS);
            }}
          >
            {t("clearFilters")}
          </Button>
        </div>
      )}

      {badSearch && <p role="alert" className="text-sm text-amber-600 dark:text-amber-400">{t("invalidSearch")}</p>}

      {state === "loading" && (
        <div className="flex justify-center py-12" role="status" aria-label={t("loading")}>
          <Loader2 className="size-6 animate-spin text-primary" />
        </div>
      )}
      {(state === "disabled" || state === "forbidden") && <Notice text={t(state)} />}
      {state === "error" && (
        <Notice text={t("error")}>
          <Button variant="outline" size="sm" onClick={() => setReload((n) => n + 1)}>{t("retry")}</Button>
        </Notice>
      )}
      {state === "ready" && !badSearch && incidents.length === 0 && <Notice text={filtering ? t("emptyFiltered") : t(noPickupView ? "noPickupEmpty" : "empty")} />}

      {state === "ready" && incidents.length > 0 && (
        <Card className="w-full min-w-0 max-w-full contain-paint gap-0 overflow-hidden rounded-xl py-0">
          <CardContent className="w-full min-w-0 max-w-full overflow-x-auto p-0">
            <table className="w-full min-w-[860px] text-sm">
              <thead className="border-b border-border bg-muted/40 text-left text-xs text-muted-foreground">
                <tr>
                  {["colDescription", "colOrder", "colShalom", "colAge", "colPriority", "colStatus", "colAssignee", "colDetected", "colUpdated"].map((key) => (
                    <th key={key} className="px-3 py-2 font-medium">{t(key)}</th>
                  ))}
                  <th className="px-3 py-2"><span className="sr-only">{t("open")}</span></th>
                </tr>
              </thead>
              <tbody className="divide-y divide-border">
                {incidents.map((i) => (
                  <tr key={i.id} className={selected === i.id ? "bg-primary/5" : "hover:bg-muted/40"}>
                    <td className="px-3 py-2">
                      <p className="font-medium text-foreground">{typeLabel(i.type_code)}</p>
                      {i.cause ? <p className="line-clamp-2 text-xs text-muted-foreground">{i.cause}</p> : null}
                    </td>
                    <td className="px-3 py-2 text-xs">
                      {i.order_id ? (
                        <>
                          <p className="text-foreground">{i.customer_name ?? t("orderNotVisible")}</p>
                          {i.product ? <p className="max-w-48 truncate text-muted-foreground" title={i.product}>{i.product}</p> : null}
                          <p className="font-mono text-muted-foreground">{shortReference(i.order_id)}</p>
                        </>
                      ) : (
                        <p className="text-muted-foreground">{i.document_id ? t("voucherWithoutOrder", { ref: shortReference(i.document_id) }) : "—"}</p>
                      )}
                    </td>
                    <td className="whitespace-nowrap px-3 py-2 text-xs">{shalomLabel(i.shalom_status)}</td>
                    <td className="whitespace-nowrap px-3 py-2 text-xs tabular-nums">{t("ageDays", { days: incidentAgeDays(i.detected_at) })}</td>
                    <td className="px-3 py-2"><span className={`rounded-full px-2 py-0.5 text-[11px] font-medium ${PRIORITY_TONE[i.priority]}`}>{t(`priority.${i.priority}`)}</span></td>
                    <td className="px-3 py-2"><span className={`whitespace-nowrap rounded-full px-2 py-0.5 text-[11px] font-medium ${STATUS_TONE[i.status]}`}>{t(`status.${i.status}`)}</span></td>
                    <td className="px-3 py-2 text-xs">{i.assignee_name ?? t("unassigned")}</td>
                    <td className="whitespace-nowrap px-3 py-2 text-xs">{limaDateTime(i.detected_at, locale)}</td>
                    <td className="whitespace-nowrap px-3 py-2 text-xs">{limaDateTime(i.updated_at, locale)}</td>
                    <td className="px-3 py-2 text-right">
                      <Button type="button" size="sm" variant="outline" className="h-7 text-xs" onClick={() => setSelected(i.id)} aria-label={t("openIncident", { code: typeLabel(i.type_code), ref: shortReference(i.order_id ?? i.document_id ?? i.id) })}>
                        {t("open")}
                      </Button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </CardContent>
        </Card>
      )}

      {state === "ready" && cursor && (
        <Button variant="outline" size="sm" onClick={() => void loadMore()} disabled={loadingMore}>
          {loadingMore ? <Loader2 className="size-4 animate-spin" /> : null}
          {t("loadMore")}
        </Button>
      )}

      {selected && (
        <IncidentDrawer
          key={selected}
          incidentId={selected}
          assignees={assignees}
          onClose={() => setSelected(null)}
          // the row is updated from what the SERVER says it is now, never from what was typed
          onLoaded={(fresh) => setIncidents((list) => list.map((i) => (i.id === fresh.id ? { ...i, ...fresh } : i)))}
        />
      )}
    </section>
  );
}

function Notice({ text, children }: { text: string; children?: React.ReactNode }) {
  return (
    <Card className="rounded-xl">
      <CardContent className="flex flex-col items-center gap-3 py-8 text-center text-sm text-muted-foreground">
        <p>{text}</p>
        {children}
      </CardContent>
    </Card>
  );
}
