"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { useLocale, useTranslations } from "next-intl";
import { Loader2, X } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Textarea } from "@/components/ui/textarea";
import { limaDateTime, shortReference } from "@/components/orders/incidents/format";
import { MAX_DISMISS_REASON, SUPERSEDED_REASONS, type CandidateBlocker, type CandidateDetail } from "@/lib/orders/recovery-candidates/types";

import { LOGISTICS_STATES, PICKUP_STATES, REVIEW_TONE, ROLES, SHIPMENT_STATES, SITUATIONS, TRACKING_STATES, isIn } from "./format";

// Detail of one candidate (F3-UI-02). READ-ONLY today: the only action offered is "set aside", and it is shown disabled with its explanation unless the
// SERVER says the caller may (permissions.dismiss). The server decides again on every request; no area is authorised yet (pending decision for Keyler).

const KNOWN_ERRORS = ["dismiss_not_authorized", "not_found", "not_identified", "reason_required", "reason_too_long", "feature_disabled", "forbidden", "operational_role_required", "invalid_request"] as const;

interface Props {
  candidateId: string;
  onClose: () => void;
  /** Called with the server's fresh state after a successful action, so the row is never updated from what was typed. */
  onChanged: () => void;
}

export function CandidateDrawer({ candidateId, onClose, onChanged }: Props) {
  const t = useTranslations("RecoveryCandidates");
  const locale = useLocale();
  const [detail, setDetail] = useState<CandidateDetail | null>(null);
  const [failed, setFailed] = useState(false);
  const [reason, setReason] = useState("");
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const sequence = useRef(0);

  const load = useCallback(async () => {
    const seq = ++sequence.current;
    setFailed(false);
    try {
      const res = await fetch(`/api/orders/recovery-candidates/${candidateId}`, { cache: "no-store" });
      if (seq !== sequence.current) return;
      if (!res.ok) return setFailed(true);
      setDetail((await res.json()) as CandidateDetail);
    } catch {
      if (seq === sequence.current) setFailed(true);
    }
  }, [candidateId]);

  useEffect(() => {
    void load();
  }, [load]);

  const dismiss = async () => {
    if (busy || !detail) return;
    const text = reason.trim();
    if (!text) return setProblem(t("errors.reason_required"));
    setBusy(true);
    setProblem(null);
    try {
      const res = await fetch(`/api/orders/recovery-candidates/${candidateId}/dismiss`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ reason: text }),
      });
      const body = (await res.json().catch(() => ({}))) as { error?: string };
      if (res.ok) {
        setReason("");
        onChanged();
        await load();
      } else if (res.status === 429) setProblem(t("errors.rate_limited"));
      else setProblem(isIn(KNOWN_ERRORS, body.error) ? t(`errors.${body.error}`) : t("errors.generic"));
    } catch {
      setProblem(t("errors.network"));
    } finally {
      setBusy(false);
    }
  };

  const c = detail?.candidate;
  const o = detail?.order ?? null;
  const e = detail?.evidence;
  const blockerList = (list: CandidateBlocker[]) => (
    <ul className="mt-1 list-disc space-y-0.5 pl-4">
      {list.map((b) => (
        <li key={b} className="text-xs">{t(`blocker.${b}`)}</li>
      ))}
    </ul>
  );
  const evidenceRows: Array<[string, string | number | null]> = e
    ? [
        ["arrivalDate", e.arrival_date],
        ["dateBasis", e.date_basis],
        ["enteredSource", e.entered_source],
        ["dueDate", e.due_date],
        ["daysSinceArrival", e.days_since_arrival],
        ["requestSituation", isIn(SITUATIONS, e.request_situation) ? t(`situation.${e.request_situation}`) : e.request_situation],
        ["requestCreatedAt", e.request_created_at ? limaDateTime(e.request_created_at, locale) : null],
      ]
    : [];

  return (
    <aside role="dialog" aria-label={t("detailTitle")} className="fixed bottom-0 right-0 top-14 z-30 flex w-full flex-col border-l border-border bg-card shadow-xl sm:max-w-[460px]">
      <div className="flex items-center justify-between border-b border-border px-5 py-3">
        <h3 className="text-base font-semibold">{t("detailTitle")}</h3>
        <Button type="button" variant="ghost" size="icon-sm" onClick={onClose} aria-label={t("closeDetail")}>
          <X className="size-4" />
        </Button>
      </div>

      <div className="flex-1 space-y-5 overflow-y-auto px-5 py-4 text-sm">
        {!detail && !failed && (
          <div className="flex justify-center py-10" role="status" aria-label={t("loading")}>
            <Loader2 className="size-5 animate-spin" />
          </div>
        )}
        {failed && (
          <div className="space-y-2">
            <p>{t("detailError")}</p>
            <Button size="sm" variant="outline" onClick={() => void load()}>{t("retry")}</Button>
          </div>
        )}

        {detail && c && (
          <>
            <section className="space-y-1">
              <p className="text-base font-semibold">{c.customer_name ?? t("orderNotVisible")}</p>
              <p className="font-mono text-xs text-muted-foreground">{t("orderRef", { ref: shortReference(c.order_id) })}</p>
              <p>
                <span className={`rounded-full px-2 py-0.5 text-[11px] font-medium ${REVIEW_TONE[c.status]}`}>{t(`status.${c.status}`)}</span>
                <span className="ml-2 text-xs text-muted-foreground">{t(`reason.${c.reason}`)} · {t(`location.${c.location}`)}</span>
              </p>
              <p className="text-xs text-muted-foreground">{t("guide")}: <span className="font-mono">{c.guide_masked}</span> · {t("episode")}: {c.destination_episode}</p>
            </section>

            {o && (
              <section className="space-y-1" aria-label={t("orderSection")}>
                <h4 className="font-semibold">{t("orderSection")}</h4>
                <dl className="grid grid-cols-1 gap-y-1 text-xs sm:grid-cols-2">
                  <Fact label={t("product")} value={o.product} />
                  <Fact label={t("destination")} value={o.destination} />
                  <Fact label={t("logisticsState")} value={isIn(LOGISTICS_STATES, o.logistics_status) ? t(`logistics.${o.logistics_status}`) : t("none")} />
                  <Fact label={t("voucher")} value={o.has_voucher ? t("voucherYes") : t("voucherNo")} />
                  <Fact label={t("shipmentState")} value={o.shipment_status === null ? t("noShipment") : isIn(SHIPMENT_STATES, o.shipment_status) ? t(`shipment.${o.shipment_status}`) : t("none")} />
                  <Fact label={t("trackingState")} value={isIn(TRACKING_STATES, o.tracking_state) ? t(`tracking.${o.tracking_state}`) : t("none")} />
                  <Fact label={t("pickupState")} value={isIn(PICKUP_STATES, o.pickup_state) ? t(`pickup.${o.pickup_state}`) : t("none")} />
                </dl>
              </section>
            )}

            <section className="space-y-1" aria-label={t("evidenceTitle")}>
              <h4 className="font-semibold">{t("evidenceTitle")}</h4>
              <p className="text-xs text-muted-foreground">{t("evidenceNote")}</p>
              <dl className="grid grid-cols-1 gap-y-1 text-xs sm:grid-cols-2">
                {evidenceRows.filter(([, v]) => v !== null).map(([key, value]) => (
                  <Fact key={key} label={t(key)} value={String(value)} />
                ))}
              </dl>
            </section>

            <section className="space-y-2" aria-label={t("blockersTitle")}>
              <h4 className="font-semibold">{t("blockersTitle")}</h4>
              <div>
                <p className="text-xs font-medium">{t("blockersStored")}</p>
                {blockerList(c.blockers)}
              </div>
              <div>
                <p className="text-xs font-medium">{t("blockersCurrent")}</p>
                {detail.current_blockers ? blockerList(detail.current_blockers) : <p className="text-xs text-muted-foreground">{c.status === "identified" ? t("blockersCurrentUnavailable") : t("blockersNotApplicable")}</p>}
              </div>
              <p className="text-xs text-muted-foreground">{t("blockersNote")}</p>
            </section>

            {detail.request && (
              <section className="space-y-1" aria-label={t("requestTitle")}>
                <h4 className="font-semibold">{t("requestTitle")}</h4>
                <p className="text-xs">{isIn(SITUATIONS, detail.request.situation) ? t(`situation.${detail.request.situation}`) : detail.request.situation}</p>
                <p className="text-xs"><span className="text-muted-foreground">{t("requestReason")}:</span> {detail.request.reason}</p>
                <p className="text-xs text-muted-foreground">{t("requestBy", { name: detail.request.requested_by_name })} · {limaDateTime(detail.request.created_at, locale)}</p>
                <p className="font-mono text-xs text-muted-foreground">{t("incidentRef", { ref: shortReference(detail.request.incident_id) })}</p>
              </section>
            )}

            <section className="space-y-2" aria-label={t("historyTitle")}>
              <h4 className="font-semibold">{t("historyTitle")}</h4>
              <ol className="space-y-2">
                {detail.history.map((h) => (
                  <li key={h.kind} className="border-l-2 border-border pl-3 text-xs">
                    <p className="font-medium">
                      {h.kind === "identified"
                        ? t("history.identified", { name: h.by_name ?? "—" })
                        : h.kind === "dismissed"
                          ? h.by_name
                            ? t("history.dismissed", { name: h.by_name })
                            : t("history.dismissedAnonymous")
                          : t("history.superseded")}
                    </p>
                    <p className="text-muted-foreground">
                      {limaDateTime(h.at, locale)}
                      {h.by_role ? ` · ${isIn(ROLES, h.by_role) ? t(`role.${h.by_role}`) : h.by_role}` : ""}
                    </p>
                    {h.kind === "dismissed" && h.reason ? <p>{t("closedReason", { reason: h.reason })}</p> : null}
                    {h.kind === "superseded" && h.reason ? <p>{isIn(SUPERSEDED_REASONS, h.reason) ? t(`superseded.${h.reason}`) : h.reason}</p> : null}
                  </li>
                ))}
              </ol>
            </section>

            <section className="space-y-2" aria-label={t("dismissTitle")}>
              <h4 className="font-semibold">{t("dismissTitle")}</h4>
              {detail.permissions.dismiss ? (
                <form
                  className="space-y-2"
                  onSubmit={(ev) => {
                    ev.preventDefault();
                    void dismiss();
                  }}
                >
                  <label htmlFor="dismiss-reason" className="text-xs font-medium">{t("dismissReasonLabel")}</label>
                  <Textarea id="dismiss-reason" value={reason} maxLength={MAX_DISMISS_REASON} rows={3} onChange={(ev) => setReason(ev.target.value)} disabled={busy} />
                  <Button type="submit" disabled={busy || reason.trim().length === 0}>
                    {busy ? <Loader2 className="size-4 animate-spin" aria-hidden /> : null}
                    {busy ? t("dismissSubmitting") : t("dismissSubmit")}
                  </Button>
                </form>
              ) : (
                <>
                  <Button type="button" variant="outline" disabled aria-describedby="dismiss-blocked">{t("dismissButton")}</Button>
                  <p id="dismiss-blocked" className="text-xs text-muted-foreground">{t(`dismissBlocked.${detail.permissions.dismiss_blocked ?? "not_authorized"}`)}</p>
                </>
              )}
              {problem && <p role="alert" className="text-xs text-red-700 dark:text-red-300">{problem}</p>}
            </section>
          </>
        )}
      </div>
    </aside>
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
