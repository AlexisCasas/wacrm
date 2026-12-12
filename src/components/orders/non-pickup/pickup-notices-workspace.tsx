"use client";

import { useCallback, useEffect, useState } from "react";
import { useLocale, useTranslations } from "next-intl";
import { BellRing, Loader2 } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { limaDateTime, shortReference } from "@/components/orders/incidents/format";
import { PhaseThreeNav } from "@/components/orders/incidents/phase-three-nav";
import {
  NOTICE_VIEWS,
  type NoticeAction,
  type NoticeHistoryRow,
  type NoticeRow,
  type NoticeSimulation,
  type NoticeViewId,
  type PickupNoticesOverview,
} from "@/lib/orders/pickup-notices/types";

// Fase 3 · F3-02B: what is waiting, blocked, sent or failed, and why. The screen prepares and simulates; it has NO button that sends,
// approves an event, picks a template or switches sending on.

type LoadState = "loading" | "ready" | "disabled" | "forbidden" | "error";

const jsonPost = (url: string, body: unknown = {}) =>
  fetch(url, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });

export function PickupNoticesWorkspace() {
  const t = useTranslations("PickupNotices");
  const locale = useLocale();
  const [view, setView] = useState<NoticeViewId>("all");
  const [data, setData] = useState<PickupNoticesOverview | null>(null);
  const [state, setState] = useState<LoadState>("loading");
  const [simulation, setSimulation] = useState<NoticeSimulation | null>(null);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [reload, setReload] = useState(0);
  const refresh = useCallback(() => setReload((n) => n + 1), []);

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        const res = await fetch(`/api/orders/pickup-notices?view=${view}`, { cache: "no-store" });
        const body = (await res.json().catch(() => ({}))) as PickupNoticesOverview & { error?: string };
        if (cancelled) return;
        if (res.ok) {
          setData(body);
          setState("ready");
        } else setState(body.error === "feature_disabled" ? "disabled" : res.status === 403 || res.status === 401 || res.status === 404 ? "forbidden" : "error");
      } catch {
        if (!cancelled) setState("error");
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [view, reload]);

  const errorText = (code: string | undefined) => (code && t.has(`errors.${code}`) ? t(`errors.${code}`) : t("errors.generic"));

  async function run(action: () => Promise<Response>, done: (body: Record<string, number>) => void) {
    setBusy(true);
    setMessage(null);
    try {
      const res = await action();
      const body = (await res.json().catch(() => ({}))) as Record<string, number> & { error?: string };
      if (res.ok) done(body);
      else setMessage(errorText(body.error));
    } catch {
      setMessage(errorText(undefined));
    } finally {
      setBusy(false);
    }
  }

  const simulate = () => run(() => jsonPost("/api/orders/pickup-notices/simulate"), (body) => setSimulation(body as unknown as NoticeSimulation));
  const prepare = () =>
    run(() => jsonPost("/api/orders/pickup-notices/prepare"), (body) => {
      setMessage(t("prepared", { created: body.created, ready: body.ready, blocked: body.blocked }));
      setSimulation(null);
      refresh();
    });
  const act = (notice: NoticeRow, action: NoticeAction) =>
    run(() => jsonPost(`/api/orders/pickup-notices/${notice.id}/actions`, { action }), () => {
      setMessage(t(`done.${action}`));
      refresh();
    });

  const sendingOn = data?.account_send_enabled && data.server_send_enabled;

  return (
    <section className="w-full min-w-0 max-w-full space-y-4" aria-labelledby="pickup-notices-title">
      <div className="flex items-center gap-3">
        <span className="flex size-10 shrink-0 items-center justify-center rounded-lg bg-primary/10 text-primary" aria-hidden>
          <BellRing className="size-5" />
        </span>
        <div className="min-w-0 flex-1">
          <h2 id="pickup-notices-title" className="text-xl font-semibold leading-tight text-foreground">{t("title")}</h2>
          <p className="text-sm text-muted-foreground">{t("subtitle")}</p>
        </div>
      </div>
      <PhaseThreeNav active="notices" />

      {state === "loading" && (
        <div className="flex justify-center py-12" role="status" aria-label={t("loading")}>
          <Loader2 className="size-6 animate-spin text-primary" />
        </div>
      )}
      {(state === "disabled" || state === "forbidden" || state === "error") && (
        <p role="alert" className="rounded-xl border border-border bg-card px-4 py-6 text-center text-sm text-muted-foreground">{t(`states.${state}`)}</p>
      )}

      {state === "ready" && data && (
        <>
          <Card>
            <CardContent className="space-y-2 pt-4 text-sm">
              <p role="status" aria-label={t("sendingState")} className="font-medium text-foreground">{sendingOn ? t("sendingOn") : t("sendingOff")}</p>
              <p className="text-muted-foreground">{data.notify_from ? t("notifyFrom", { date: data.notify_from.slice(0, 10) }) : t("notifyFromMissing")}</p>
              <ul className="space-y-1 text-muted-foreground">
                {data.policies.map((p) => (
                  <li key={p.kind}>
                    <span className="font-medium text-foreground">{t(`kind.${p.kind}`)}:</span> {t(`decision.${p.decision}`)} ·{" "}
                    {p.template_name ? `${p.template_name} (${p.template_language}) · ${p.template_status ?? t("notSynced")}` : t("noTemplate")}
                    {p.template_problem && p.template_name ? ` · ${t(`reason.${p.template_problem}`)}` : ""}
                  </li>
                ))}
                <li>{t("existingNotices")}</li>
              </ul>
              <div className="flex flex-wrap gap-2 pt-1">
                <Button type="button" variant="outline" disabled={busy} onClick={simulate}>{t("simulate")}</Button>
                <Button type="button" disabled={busy || !data.notify_from} onClick={prepare}>{t("prepare")}</Button>
              </div>
              {message && <p role="status" className="text-foreground">{message}</p>}
            </CardContent>
          </Card>

          {simulation && <Simulation simulation={simulation} />}

          <div className="flex flex-wrap gap-2" role="group" aria-label={t("filter")}>
            {(Object.keys(NOTICE_VIEWS) as NoticeViewId[]).map((id) => (
              <Button key={id} type="button" size="sm" variant={view === id ? "default" : "outline"} aria-pressed={view === id} onClick={() => setView(id)}>
                {t(`view.${id}`)}
              </Button>
            ))}
          </div>

          {data.notices.length === 0 ? (
            <p className="rounded-xl border border-border bg-card px-4 py-6 text-center text-sm text-muted-foreground">{t("empty")}</p>
          ) : (
            <ul className="space-y-2" aria-label={t("list")}>
              {data.notices.map((n) => <Notice key={n.id} notice={n} busy={busy} onAct={act} />)}
            </ul>
          )}
          {data.truncated && <p className="text-sm text-muted-foreground">{t("truncated")}</p>}

          {data.advisor.length > 0 && (
            <div>
              <h3 className="text-base font-semibold text-foreground">{t("advisorTitle")}</h3>
              <ul className="mt-2 space-y-1 text-sm text-muted-foreground" aria-label={t("advisorTitle")}>
                {data.advisor.map((a) => (
                  <li key={a.id} className="rounded-lg border border-border bg-card px-3 py-2">
                    <span className="text-foreground">{a.customer_name ?? shortReference(a.order_id)}</span> · {limaDateTime(a.created_at, locale)} ·{" "}
                    {a.status === "sent" ? t(a.read_at ? "advisorRead" : "advisorUnread") : t(`advisorSkip.${a.skip_reason}`)}
                  </li>
                ))}
              </ul>
            </div>
          )}
        </>
      )}
    </section>
  );
}

function Simulation({ simulation }: { simulation: NoticeSimulation }) {
  const t = useTranslations("PickupNotices");
  return (
    <Card>
      <CardContent className="space-y-2 pt-4 text-sm" role="region" aria-label={t("simulationTitle")}>
        <h3 className="font-semibold text-foreground">{t("simulationTitle")}</h3>
        <p className="text-muted-foreground">{t("simulationNote")}</p>
        {simulation.notify_from_missing && <p className="text-muted-foreground">{t("notifyFromMissing")}</p>}
        <ul className="text-muted-foreground">
          {simulation.counts.map((c) => <li key={`${c.kind}:${c.result}`}>{t(`kind.${c.kind}`)} · {t(`result.${c.result}`)}: {c.count}</li>)}
          {simulation.counts.length === 0 && <li>{t("empty")}</li>}
        </ul>
        <ul className="space-y-1">
          {simulation.sample.map((s) => (
            <li key={`${s.order_id}:${s.kind}`} className="text-foreground">
              {s.customer_name ?? shortReference(s.order_id)} · {t(`kind.${s.kind}`)} · {t(`result.${s.result}`)}
              {s.blockers.length > 0 && <span className="text-muted-foreground"> — {s.blockers.map((b) => t(`reason.${b}`)).join("; ")}</span>}
            </li>
          ))}
        </ul>
      </CardContent>
    </Card>
  );
}

function Notice({ notice, busy, onAct }: { notice: NoticeRow; busy: boolean; onAct: (n: NoticeRow, a: NoticeAction) => void }) {
  const t = useTranslations("PickupNotices");
  const locale = useLocale();
  const [history, setHistory] = useState<NoticeHistoryRow[] | null>(null);
  const [failed, setFailed] = useState(false);
  const reason = (code: string) => (t.has(`reason.${code}`) ? t(`reason.${code}`) : code);

  async function toggle() {
    if (history) return setHistory(null);
    setFailed(false);
    try {
      const res = await fetch(`/api/orders/pickup-notices/${notice.id}`, { cache: "no-store" });
      if (!res.ok) return setFailed(true);
      setHistory(((await res.json()) as { events: NoticeHistoryRow[] }).events);
    } catch {
      setFailed(true);
    }
  }

  const name = notice.customer_name ?? shortReference(notice.order_id);
  return (
    <li className="rounded-xl border border-border bg-card px-4 py-3 text-sm" aria-label={`${name} · ${t(`kind.${notice.kind}`)}`}>
      <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
        <span className="font-medium text-foreground">{name}</span>
        <span className="text-muted-foreground">{t(`kind.${notice.kind}`)}</span>
        <span className="rounded-full border border-border px-2 py-0.5 text-xs text-foreground">{t(`status.${notice.status}`)}</span>
        {notice.delivery && <span className="rounded-full border border-border px-2 py-0.5 text-xs text-foreground">{t(`delivery.${notice.delivery}`)}</span>}
      </div>
      <p className="mt-1 text-muted-foreground">
        {t("detail", { guide: notice.guide_masked, arrival: notice.arrival_date ?? "—", due: notice.due_date ?? "—", recipient: notice.recipient_masked ?? "—", attempt: notice.attempt })}
      </p>
      {notice.blockers.length > 0 ? (
        <p className="text-muted-foreground">{notice.blockers.map(reason).join("; ")}</p>
      ) : (
        notice.reason && <p className="text-muted-foreground">{reason(notice.reason)}</p>
      )}
      {notice.delivery_error && <p className="text-muted-foreground">{notice.delivery_error}</p>}
      <div className="mt-2 flex flex-wrap gap-2">
        <Button type="button" size="sm" variant="ghost" aria-expanded={history !== null} onClick={toggle}>{t("history")}</Button>
        {notice.status === "failed" && notice.retryable && (
          <Button type="button" size="sm" variant="outline" disabled={busy} onClick={() => onAct(notice, "retry")}>{t("retry")}</Button>
        )}
        {notice.status === "uncertain" && (
          <>
            <Button type="button" size="sm" variant="outline" disabled={busy} onClick={() => onAct(notice, "confirm_sent")}>{t("confirmSent")}</Button>
            <Button type="button" size="sm" variant="outline" disabled={busy} onClick={() => onAct(notice, "confirm_not_sent")}>{t("confirmNotSent")}</Button>
          </>
        )}
      </div>
      {failed && <p role="alert" className="text-muted-foreground">{t("errors.generic")}</p>}
      {history && (
        <ol className="mt-2 space-y-1 border-l border-border pl-3 text-muted-foreground" aria-label={t("history")}>
          {history.map((e) => (
            <li key={e.id}>
              {limaDateTime(e.created_at, locale)} · {t(`event.${e.event}`)}
              {e.by_person ? ` · ${t("byPerson")}` : ""}
              {e.reason ? ` · ${reason(e.reason)}` : ""}
            </li>
          ))}
        </ol>
      )}
    </li>
  );
}
