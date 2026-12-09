"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import Link from "next/link";
import { useLocale, useTranslations } from "next-intl";
import { ArrowLeft, Loader2, PackageSearch, Search } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { limaDateTime, shortReference } from "@/components/orders/incidents/format";
import { CANDIDATE_REASONS, CANDIDATE_STATUSES, type CandidateList, type CandidateListItem } from "@/lib/orders/recovery-candidates/types";

import { CandidateDrawer } from "./candidate-drawer";
import { IdentifyCandidatesButton } from "./identify-candidates-button";
import { REVIEW_TONE } from "./format";

// "Candidatos de recuperación" inbox (F3-UI-02). It only shows what the server returns: filtering, paging and every rule live there and in the database.
// A candidate is an order flagged for an internal REVIEW, never a resellable product or an authorisation (F3-04A). It does not depend on the detectors.

const ALL = "__all__";
type LoadState = "loading" | "ready" | "disabled" | "forbidden" | "error";
interface Filters {
  status: string;
  reason: string;
  q: string;
}
const NO_FILTERS: Filters = { status: ALL, reason: ALL, q: "" };

export function RecoveryCandidatesWorkspace() {
  const t = useTranslations("RecoveryCandidates");
  const locale = useLocale();
  const [filters, setFilters] = useState<Filters>(NO_FILTERS);
  const [searchInput, setSearchInput] = useState("");
  const [candidates, setCandidates] = useState<CandidateListItem[]>([]);
  const [cursor, setCursor] = useState<string | null>(null);
  const [state, setState] = useState<LoadState>("loading");
  const [badSearch, setBadSearch] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [selected, setSelected] = useState<string | null>(null);
  const [reload, setReload] = useState(0);
  const sequence = useRef(0);

  const fetchPage = useCallback(
    async (after: string | null) => {
      const params = new URLSearchParams();
      if (filters.status !== ALL) params.set("status", filters.status);
      if (filters.reason !== ALL) params.set("reason", filters.reason);
      if (filters.q) params.set("q", filters.q);
      if (after) params.set("cursor", after);
      try {
        const res = await fetch(`/api/orders/recovery-candidates?${params.toString()}`, { cache: "no-store" });
        if (res.ok) return { kind: "ok" as const, body: (await res.json()) as CandidateList };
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
        setCandidates(result.body.candidates);
        setCursor(result.body.next_cursor);
        setState("ready");
        return;
      }
      setCandidates([]);
      setCursor(null);
      if (result.kind === "invalid_search") {
        setBadSearch(true);
        setState("ready");
      } else setState(result.kind);
    })();
  }, [fetchPage, reload]);

  const loadMore = async () => {
    if (!cursor || loadingMore) return;
    const seq = sequence.current;
    setLoadingMore(true);
    const result = await fetchPage(cursor);
    if (seq !== sequence.current) return;
    setLoadingMore(false);
    if (result.kind !== "ok") return setState("error");
    setCandidates((previous) => {
      const seen = new Set(previous.map((c) => c.id));
      return [...previous, ...result.body.candidates.filter((c) => !seen.has(c.id))];
    });
    setCursor(result.body.next_cursor);
  };

  const set = (key: keyof Filters) => (value: string | null) => value && setFilters((f) => ({ ...f, [key]: value }));
  const filtering = JSON.stringify(filters) !== JSON.stringify(NO_FILTERS);

  const filter = (key: "status" | "reason", label: string, options: Array<[string, string]>, current: string) => (
    <Select value={filters[key]} onValueChange={set(key)}>
      <SelectTrigger aria-label={label} className="h-10 w-full rounded-lg sm:w-56">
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
    <section className="space-y-4" aria-labelledby="candidates-title">
      <div className="flex flex-wrap items-center gap-3">
        <span className="flex size-10 shrink-0 items-center justify-center rounded-lg bg-primary/10 text-primary" aria-hidden>
          <PackageSearch className="size-5" />
        </span>
        <div className="min-w-0 flex-1">
          <h2 id="candidates-title" className="text-xl font-semibold leading-tight text-foreground">{t("title")}</h2>
          <p className="text-sm text-muted-foreground">{t("subtitle")}</p>
        </div>
        <Link href="/logistics-audit" className="inline-flex items-center gap-1 text-sm text-primary hover:underline">
          <ArrowLeft className="size-4" aria-hidden />
          {t("back")}
        </Link>
      </div>

      {state !== "disabled" && state !== "forbidden" && (
        <>
          <p className="rounded-lg border border-border bg-muted/40 px-3 py-2 text-xs text-muted-foreground">{t("notice")}</p>
          <IdentifyCandidatesButton onDone={() => setReload((n) => n + 1)} />
          <div className="flex flex-col gap-2 lg:flex-row lg:flex-wrap lg:items-center">
            <form
              className="flex min-w-56 flex-1 gap-2"
              onSubmit={(e) => {
                e.preventDefault();
                setFilters((f) => ({ ...f, q: searchInput.trim() }));
              }}
            >
              <Input value={searchInput} onChange={(e) => setSearchInput(e.target.value)} maxLength={80} aria-label={t("searchLabel")} placeholder={t("searchPlaceholder")} className="h-10 rounded-lg" />
              <Button type="submit" variant="outline" className="h-10" aria-label={t("search")}>
                <Search className="size-4" aria-hidden />
              </Button>
            </form>
            {filter("status", t("statusFilter"), [[ALL, t("allStatuses")], ...CANDIDATE_STATUSES.map((s): [string, string] => [s, t(`status.${s}`)])], filters.status === ALL ? t("allStatuses") : t(`status.${filters.status}`))}
            {filter("reason", t("reasonFilter"), [[ALL, t("allReasons")], ...CANDIDATE_REASONS.map((r): [string, string] => [r, t(`reason.${r}`)])], filters.reason === ALL ? t("allReasons") : t(`reason.${filters.reason}`))}
            <Button
              type="button"
              variant="ghost"
              size="sm"
              disabled={!filtering && !searchInput}
              onClick={() => {
                setSearchInput("");
                setFilters(NO_FILTERS);
              }}
            >
              {t("clear")}
            </Button>
          </div>
        </>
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
      {state === "ready" && !badSearch && candidates.length === 0 && <Notice text={filtering ? t("emptyFiltered") : t("empty")} />}

      {state === "ready" && candidates.length > 0 && (
        <Card className="gap-0 overflow-hidden rounded-xl py-0">
          <CardContent className="overflow-x-auto p-0">
            <table className="w-full min-w-[820px] text-sm">
              <thead className="border-b border-border bg-muted/40 text-left text-xs text-muted-foreground">
                <tr>
                  {["colOrder", "colReason", "colLocation", "colStatus", "colBlockers", "colIdentified"].map((key) => (
                    <th key={key} className="px-3 py-2 font-medium">{t(key)}</th>
                  ))}
                  <th className="px-3 py-2"><span className="sr-only">{t("open")}</span></th>
                </tr>
              </thead>
              <tbody className="divide-y divide-border">
                {candidates.map((c) => (
                  <tr key={c.id} className={selected === c.id ? "bg-primary/5" : "hover:bg-muted/40"}>
                    <td className="px-3 py-2 text-xs">
                      <p className="text-foreground">{c.customer_name ?? t("orderNotVisible")}</p>
                      <p className="font-mono text-muted-foreground">{shortReference(c.order_id)}</p>
                    </td>
                    <td className="px-3 py-2 text-xs">{t(`reason.${c.reason}`)}</td>
                    <td className="px-3 py-2 text-xs">{t(`location.${c.location}`)}</td>
                    <td className="px-3 py-2"><span className={`whitespace-nowrap rounded-full px-2 py-0.5 text-[11px] font-medium ${REVIEW_TONE[c.status]}`}>{t(`status.${c.status}`)}</span></td>
                    <td className="px-3 py-2 text-xs">
                      {c.blockers.map((b) => (
                        <p key={b}>{t(`blocker.${b}`)}</p>
                      ))}
                    </td>
                    <td className="whitespace-nowrap px-3 py-2 text-xs">{limaDateTime(c.identified_at, locale)}</td>
                    <td className="px-3 py-2 text-right">
                      <Button type="button" size="sm" variant="outline" className="h-7 text-xs" onClick={() => setSelected(c.id)} aria-label={t("openCandidate", { ref: shortReference(c.order_id) })}>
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

      {selected && <CandidateDrawer key={selected} candidateId={selected} onClose={() => setSelected(null)} onChanged={() => setReload((n) => n + 1)} />}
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
