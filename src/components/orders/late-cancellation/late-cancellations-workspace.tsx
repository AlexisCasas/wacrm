"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import Link from "next/link";
import { useLocale, useTranslations } from "next-intl";
import { ArrowLeft, Ban, Loader2, Search } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { LateCancellationReviewPanel } from "@/components/orders/late-cancellation/late-cancellation-review-panel";
import { limaDateTime, shortReference, STATUS_TONE } from "@/components/orders/incidents/format";
import {
  LATE_REFUSALS,
  LATE_SITUATIONS,
  MAX_LATE_REASON,
  MIN_ORDER_SEARCH,
  type LateRequestCreated,
  type LateRequestItem,
  type LateRequestList,
  type OrderCandidate,
  type OrderCandidateList,
} from "@/lib/orders/late-cancellation/types";

// "Cancelaciones tardías" (F3-UI-01). It only shows what the server returns and sends ONE kind of write: a request (order, reason, key).
// Eligibility shown here is a PREVIEW; the database decides again and its answer is shown as it comes. A request never cancels, approves,
// refunds, stops tracking, touches payments or messages a customer: this screen has no control for any of that.

type LoadState = "loading" | "ready" | "disabled" | "forbidden" | "error";
type Notice = { kind: "success" | "info" | "error"; text: string } | null;

const KNOWN_ERRORS = [
  ...LATE_REFUSALS,
  "feature_disabled",
  "forbidden",
  "operational_role_required",
  "not_found",
  "invalid_order",
  "reason_required",
  "reason_too_long",
  "invalid_request_key",
  "invalid_request",
  "request_key_conflict",
  "rate_limited",
  "cross_origin_refused",
] as const;
const LOGISTICS_STATES = ["pending_voucher", "voucher_validated", "packing", "ready_for_dispatch"] as const;
const SHIPMENT_STATES = ["registered", "at_origin", "in_transit", "at_destination", "delivered"] as const;
const TRACKING_STATES = ["active", "requires_attention", "stopped", "delivered"] as const;
const PICKUP_STATES = ["none", "waiting_pickup", "alerted_15d", "abandoned", "completed"] as const;
const ROLES = ["logistics", "supervisor", "commercial", "none"] as const;

const isIn = <T extends string>(list: readonly T[], value: string | null): value is T => value !== null && (list as readonly string[]).includes(value);

export function LateCancellationsWorkspace() {
  const t = useTranslations("LateCancellations");
  const locale = useLocale();

  // ----- list of registered requests
  const [requests, setRequests] = useState<LateRequestItem[]>([]);
  const [cursor, setCursor] = useState<string | null>(null);
  const [state, setState] = useState<LoadState>("loading");
  const [loadingMore, setLoadingMore] = useState(false);
  const [reviewRequestId, setReviewRequestId] = useState<string | null>(null);
  const [listInput, setListInput] = useState("");
  const [listQuery, setListQuery] = useState("");
  const [badSearch, setBadSearch] = useState(false);
  const [reload, setReload] = useState(0);
  const sequence = useRef(0);

  const fetchPage = useCallback(
    async (after: string | null) => {
      const params = new URLSearchParams();
      if (listQuery) params.set("q", listQuery);
      if (after) params.set("cursor", after);
      try {
        const res = await fetch(`/api/orders/late-cancellations?${params.toString()}`, { cache: "no-store" });
        if (res.ok) return { kind: "ok" as const, body: (await res.json()) as LateRequestList };
        const body = (await res.json().catch(() => ({}))) as { error?: string };
        if (body.error === "invalid_search") return { kind: "invalid_search" as const };
        if (res.status === 403) return { kind: body.error === "feature_disabled" ? ("disabled" as const) : ("forbidden" as const) };
        return { kind: res.status === 401 ? ("forbidden" as const) : ("error" as const) };
      } catch {
        return { kind: "error" as const };
      }
    },
    [listQuery],
  );

  // First page on every search change or reload. A slower, older answer is ignored.
  useEffect(() => {
    const seq = ++sequence.current;
    void (async () => {
      setState("loading");
      setBadSearch(false);
      setLoadingMore(false);
      const result = await fetchPage(null);
      if (seq !== sequence.current) return;
      if (result.kind === "ok") {
        setRequests(result.body.requests);
        setCursor(result.body.next_cursor);
        setState("ready");
        return;
      }
      setRequests([]);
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
    setRequests((previous) => {
      const seen = new Set(previous.map((r) => r.id));
      return [...previous, ...result.body.requests.filter((r) => !seen.has(r.id))];
    });
    setCursor(result.body.next_cursor);
  };

  // ----- new request
  const [orderInput, setOrderInput] = useState("");
  const [searching, setSearching] = useState(false);
  const [searchError, setSearchError] = useState<string | null>(null);
  const [candidates, setCandidates] = useState<OrderCandidate[] | null>(null);
  const [chosen, setChosen] = useState<OrderCandidate | null>(null);
  const [reason, setReason] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const [notice, setNotice] = useState<Notice>(null);
  const searchSeq = useRef(0);
  // One key per (order, reason): repeating the SAME request (a double click, a retry after a lost answer) can never register twice.
  const keyRef = useRef<{ signature: string; key: string } | null>(null);

  const requestKey = (orderId: string, text: string) => {
    const signature = `${orderId}\u0000${text}`;
    if (keyRef.current?.signature !== signature) keyRef.current = { signature, key: crypto.randomUUID() };
    return keyRef.current.key;
  };

  const errorText = (code: string | undefined) => (isIn(KNOWN_ERRORS, code ?? null) ? t(`errors.${code as (typeof KNOWN_ERRORS)[number]}`) : t("errors.generic"));

  const searchOrders = async () => {
    const q = orderInput.trim();
    if (q.length < MIN_ORDER_SEARCH) {
      setSearchError(t("searchHint"));
      return;
    }
    const seq = ++searchSeq.current;
    setSearching(true);
    setSearchError(null);
    setNotice(null);
    try {
      const res = await fetch(`/api/orders/late-cancellations/orders?q=${encodeURIComponent(q)}`, { cache: "no-store" });
      if (seq !== searchSeq.current) return;
      if (res.ok) setCandidates(((await res.json()) as OrderCandidateList).orders);
      else {
        const body = (await res.json().catch(() => ({}))) as { error?: string };
        setCandidates(null);
        setSearchError(body.error === "invalid_search" ? t("searchHint") : errorText(body.error));
      }
    } catch {
      if (seq === searchSeq.current) {
        setCandidates(null);
        setSearchError(t("errors.network"));
      }
    } finally {
      if (seq === searchSeq.current) setSearching(false);
    }
  };

  const choose = (order: OrderCandidate) => {
    setChosen(order);
    setNotice(null);
  };

  const submit = async () => {
    if (!chosen || submitting) return;
    const text = reason.trim();
    if (!text) return setNotice({ kind: "error", text: t("errors.reason_required") });
    setSubmitting(true);
    setNotice(null);
    try {
      const res = await fetch("/api/orders/late-cancellations", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ order_id: chosen.id, reason: text, request_key: requestKey(chosen.id, text) }),
      });
      const body = (await res.json().catch(() => ({}))) as Partial<LateRequestCreated> & { error?: string };
      if (res.ok && body.incident_id) {
        const ref = shortReference(body.incident_id);
        setNotice({
          kind: body.created ? "success" : "info",
          text: body.already_open ? t("alreadyOpen", { ref }) : body.created ? t("success", { ref }) : t("replayed", { ref }),
        });
        // what the server now says, not what was typed
        setChosen(null);
        setReason("");
        setCandidates(null);
        setOrderInput("");
        keyRef.current = null;
        setReload((n) => n + 1);
      } else {
        setNotice({ kind: "error", text: res.status === 429 ? t("errors.rate_limited") : errorText(body.error) });
      }
    } catch {
      // the key is kept: pressing again repeats the SAME request
      setNotice({ kind: "error", text: t("errors.network") });
    } finally {
      setSubmitting(false);
    }
  };

  const eligibilityText = (order: OrderCandidate) => {
    const e = order.eligibility;
    if (e.eligible) return t(`eligibility.${e.situation}`);
    return e.reason === "already_open" ? t("eligibility.already_open", { ref: shortReference(order.open_request?.incident_id ?? order.id) }) : t(`eligibility.${e.reason}`);
  };

  const canSubmit = !!chosen && chosen.eligibility.eligible && reason.trim().length > 0 && reason.length <= MAX_LATE_REASON && !submitting;
  const listFiltering = listQuery !== "";

  return (
    <section className="space-y-4" aria-labelledby="late-cancellations-title">
      <div className="flex flex-wrap items-center gap-3">
        <span className="flex size-10 shrink-0 items-center justify-center rounded-lg bg-primary/10 text-primary" aria-hidden>
          <Ban className="size-5" />
        </span>
        <div className="min-w-0 flex-1">
          <h2 id="late-cancellations-title" className="text-xl font-semibold leading-tight text-foreground">{t("title")}</h2>
          <p className="text-sm text-muted-foreground">{t("subtitle")}</p>
        </div>
        <Link href="/logistics-audit" className="inline-flex items-center gap-1 text-sm text-primary hover:underline">
          <ArrowLeft className="size-4" aria-hidden />
          {t("back")}
        </Link>
      </div>

      {(state === "disabled" || state === "forbidden") && <InfoCard text={t(state)} />}

      {state !== "disabled" && state !== "forbidden" && (
        <>
          <p className="rounded-lg border border-border bg-muted/40 px-3 py-2 text-xs text-muted-foreground">{t("notice")}</p>

          <Card className="rounded-xl">
            <CardContent className="space-y-3 py-4">
              <h3 className="text-sm font-semibold text-foreground">{t("newTitle")}</h3>

              {!chosen && (
                <>
                  <form
                    className="flex gap-2"
                    onSubmit={(e) => {
                      e.preventDefault();
                      void searchOrders();
                    }}
                  >
                    <Input
                      value={orderInput}
                      onChange={(e) => setOrderInput(e.target.value)}
                      maxLength={80}
                      aria-label={t("searchLabel")}
                      placeholder={t("searchPlaceholder")}
                      className="h-10 rounded-lg"
                    />
                    <Button type="submit" variant="outline" className="h-10" disabled={searching}>
                      {searching ? <Loader2 className="size-4 animate-spin" aria-hidden /> : <Search className="size-4" aria-hidden />}
                      {t("search")}
                    </Button>
                  </form>
                  {searchError && <p role="alert" className="text-sm text-amber-600 dark:text-amber-400">{searchError}</p>}
                  {candidates && candidates.length === 0 && <p className="text-sm text-muted-foreground">{t("noOrders")}</p>}
                  {candidates && candidates.length > 0 && (
                    <ul className="divide-y divide-border rounded-lg border border-border" aria-label={t("results")}>
                      {candidates.map((o) => (
                        <li key={o.id} className="flex flex-wrap items-center gap-3 px-3 py-2 text-sm">
                          <div className="min-w-0 flex-1">
                            <p className="font-medium text-foreground">{o.customer_name}</p>
                            <p className="text-xs text-muted-foreground">
                              <span className="font-mono">{shortReference(o.id)}</span> · {o.product} · {o.destination}
                            </p>
                            <p className={`text-xs ${o.eligibility.eligible ? "text-emerald-700 dark:text-emerald-300" : "text-muted-foreground"}`}>{eligibilityText(o)}</p>
                          </div>
                          <Button type="button" size="sm" variant="outline" onClick={() => choose(o)} aria-label={`${t("select")} ${o.customer_name} ${shortReference(o.id)}`}>
                            {t("select")}
                          </Button>
                        </li>
                      ))}
                    </ul>
                  )}
                </>
              )}

              {chosen && (
                <div className="space-y-3">
                  <div className="rounded-lg border border-border p-3" aria-label={t("selected")}>
                    <div className="flex flex-wrap items-start justify-between gap-2">
                      <div>
                        <p className="font-medium text-foreground">{chosen.customer_name}</p>
                        <p className="text-xs text-muted-foreground">
                          {t("orderRef", { ref: shortReference(chosen.id) })} · {chosen.product}
                        </p>
                      </div>
                      <Button type="button" variant="ghost" size="sm" onClick={() => setChosen(null)} disabled={submitting}>
                        {t("change")}
                      </Button>
                    </div>
                    <dl className="mt-2 grid grid-cols-1 gap-x-4 gap-y-1 text-xs sm:grid-cols-2">
                      <Fact label={t("destination")} value={chosen.destination} />
                      <Fact label={t("logisticsState")} value={isIn(LOGISTICS_STATES, chosen.logistics_status) ? t(`logistics.${chosen.logistics_status}`) : t("none")} />
                      <Fact label={t("voucher")} value={chosen.has_voucher ? t("voucherYes") : t("voucherNo")} />
                      <Fact
                        label={t("shipmentState")}
                        value={chosen.shipment_status === null ? t("noShipment") : isIn(SHIPMENT_STATES, chosen.shipment_status) ? t(`shipment.${chosen.shipment_status}`) : t("none")}
                      />
                      {chosen.shipment_status !== null && (
                        <>
                          <Fact label={t("trackingState")} value={isIn(TRACKING_STATES, chosen.tracking_state) ? t(`tracking.${chosen.tracking_state}`) : t("none")} />
                          <Fact label={t("pickupState")} value={isIn(PICKUP_STATES, chosen.pickup_state) ? t(`pickup.${chosen.pickup_state}`) : t("none")} />
                        </>
                      )}
                    </dl>
                    <p className={`mt-2 text-xs ${chosen.eligibility.eligible ? "text-emerald-700 dark:text-emerald-300" : "text-amber-700 dark:text-amber-300"}`}>{eligibilityText(chosen)}</p>
                  </div>

                  {chosen.eligibility.eligible && (
                    <form
                      className="space-y-2"
                      onSubmit={(e) => {
                        e.preventDefault();
                        void submit();
                      }}
                    >
                      <label htmlFor="late-cancellation-reason" className="text-sm font-medium text-foreground">{t("reasonLabel")}</label>
                      <p className="text-xs text-muted-foreground">{t("reasonHelp")}</p>
                      <Textarea id="late-cancellation-reason" value={reason} maxLength={MAX_LATE_REASON} rows={3} onChange={(e) => setReason(e.target.value)} disabled={submitting} />
                      <div className="flex items-center justify-between gap-2">
                        <span className="text-xs text-muted-foreground">{t("reasonCount", { count: reason.length })}</span>
                        <Button type="submit" disabled={!canSubmit}>
                          {submitting ? <Loader2 className="size-4 animate-spin" aria-hidden /> : null}
                          {submitting ? t("submitting") : t("submit")}
                        </Button>
                      </div>
                    </form>
                  )}
                </div>
              )}

              {notice && (
                <p
                  role={notice.kind === "error" ? "alert" : "status"}
                  className={`rounded-lg px-3 py-2 text-sm ${
                    notice.kind === "error" ? "bg-red-500/10 text-red-700 dark:text-red-300" : notice.kind === "success" ? "bg-emerald-500/10 text-emerald-700 dark:text-emerald-300" : "bg-sky-500/10 text-sky-700 dark:text-sky-300"
                  }`}
                >
                  {notice.text}
                </p>
              )}
            </CardContent>
          </Card>

          <div className="space-y-2">
            <h3 className="text-sm font-semibold text-foreground">{t("listTitle")}</h3>
            <div className="flex flex-col gap-2 sm:flex-row sm:items-center">
              <form
                className="flex min-w-56 flex-1 gap-2"
                onSubmit={(e) => {
                  e.preventDefault();
                  setListQuery(listInput.trim());
                }}
              >
                <Input value={listInput} onChange={(e) => setListInput(e.target.value)} maxLength={36} aria-label={t("listSearchLabel")} placeholder={t("listSearchPlaceholder")} className="h-10 rounded-lg" />
                <Button type="submit" variant="outline" className="h-10" aria-label={t("listSearchButton")}>
                  <Search className="size-4" aria-hidden />
                </Button>
              </form>
              <Button
                type="button"
                variant="ghost"
                size="sm"
                disabled={!listFiltering && !listInput}
                onClick={() => {
                  setListInput("");
                  setListQuery("");
                }}
              >
                {t("clear")}
              </Button>
            </div>
          </div>
        </>
      )}

      {badSearch && <p role="alert" className="text-sm text-amber-600 dark:text-amber-400">{t("invalidSearch")}</p>}

      {state === "loading" && (
        <div className="flex justify-center py-8" role="status" aria-label={t("loading")}>
          <Loader2 className="size-6 animate-spin text-primary" />
        </div>
      )}
      {state === "error" && (
        <InfoCard text={t("error")}>
          <Button variant="outline" size="sm" onClick={() => setReload((n) => n + 1)}>{t("retry")}</Button>
        </InfoCard>
      )}
      {state === "ready" && !badSearch && requests.length === 0 && <InfoCard text={listFiltering ? t("emptyFiltered") : t("empty")} />}

      {state === "ready" && reviewRequestId && (
        <LateCancellationReviewPanel requestId={reviewRequestId} onClose={() => setReviewRequestId(null)} locale={locale} />
      )}

      {state === "ready" && requests.length > 0 && (
        <Card className="gap-0 overflow-hidden rounded-xl py-0">
          <CardContent className="overflow-x-auto p-0">
            <table className="w-full min-w-[820px] text-sm">
              <thead className="border-b border-border bg-muted/40 text-left text-xs text-muted-foreground">
                <tr>
                  {["colOrder", "colSituation", "colReason", "colRequester", "colDate", "colIncident"].map((key) => (
                    <th key={key} className="px-3 py-2 font-medium">{t(key)}</th>
                  ))}
                </tr>
              </thead>
              <tbody className="divide-y divide-border">
                {requests.map((r) => (
                  <tr key={r.id} className="hover:bg-muted/40">
                    <td className="px-3 py-2 text-xs">
                      <p className="text-foreground">{r.customer_name ?? t("orderNotVisible")}</p>
                      <p className="font-mono text-muted-foreground">{shortReference(r.order_id)}</p>
                    </td>
                    <td className="px-3 py-2 text-xs">{isIn(LATE_SITUATIONS, r.situation) ? t(`situation.${r.situation}`) : r.situation}</td>
                    <td className="max-w-64 px-3 py-2 text-xs"><p className="line-clamp-3 break-words">{r.reason}</p></td>
                    <td className="px-3 py-2 text-xs">
                      <p className="text-foreground">{r.requested_by_name}</p>
                      <p className="text-muted-foreground">{isIn(ROLES, r.requested_by_role) ? t(`role.${r.requested_by_role}`) : r.requested_by_role}</p>
                    </td>
                    <td className="whitespace-nowrap px-3 py-2 text-xs">{limaDateTime(r.created_at, locale)}</td>
                    <td className="px-3 py-2 text-xs">
                      <p className="font-mono">{t("incidentRef", { ref: shortReference(r.incident_id) })}</p>
                      {r.incident_status ? (
                        <span className={`mt-0.5 inline-block whitespace-nowrap rounded-full px-2 py-0.5 text-[11px] font-medium ${STATUS_TONE[r.incident_status]}`}>{t(`incidentStatus.${r.incident_status}`)}</span>
                      ) : (
                        <span className="text-muted-foreground">{t("incidentNotVisible")}</span>
                      )}
                      {r.incident_assignee ? <p className="text-muted-foreground">{r.incident_assignee}</p> : null}
                      <Button type="button" size="sm" variant="outline" className="mt-2" onClick={() => setReviewRequestId(r.id)}>
                        {locale.startsWith("es") ? "Ver revisión" : locale.startsWith("ko") ? "검토 보기" : "Review"}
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
    </section>
  );
}

function Fact({ label, value }: { label: string; value: string }) {
  return (
    <div className="flex gap-1">
      <dt className="text-muted-foreground">{label}:</dt>
      <dd className="text-foreground">{value}</dd>
    </div>
  );
}

function InfoCard({ text, children }: { text: string; children?: React.ReactNode }) {
  return (
    <Card className="rounded-xl">
      <CardContent className="flex flex-col items-center gap-3 py-8 text-center text-sm text-muted-foreground">
        <p>{text}</p>
        {children}
      </CardContent>
    </Card>
  );
}
