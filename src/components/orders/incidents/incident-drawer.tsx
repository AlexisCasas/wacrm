"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import Link from "next/link";
import { useLocale, useTranslations } from "next-intl";
import { Loader2, X } from "lucide-react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { Textarea } from "@/components/ui/textarea";
import {
  MAX_EVIDENCE_NOTE,
  MAX_REASON,
  type IncidentAction,
  type IncidentAssignee,
  type IncidentDetail,
  type IncidentListItem,
} from "@/lib/orders/incidents/inbox-types";

import { STATUS_TONE, limaDateTime, shortReference } from "./format";

type Form = "resolve" | "reopen" | "evidence" | "dismiss" | null;

const KNOWN_ERRORS = [
  "stale_version", "resolved", "already_resolved", "advance_decision_pending", "late_decision_pending", "supervisor_required", "invalid_assignee", "not_in_progress", "not_resolved", "active_duplicate",
  "forbidden", "feature_disabled", "operational_role_required", "invalid_evidence", "evidence_required", "resolution_required", "reason_required",
];
/** Refusals that mean "what you are looking at is no longer true": offer to reload. */
const OUTDATED = ["stale_version", "resolved", "already_resolved", "not_in_progress", "not_resolved", "active_duplicate"];

export function IncidentDrawer({
  incidentId,
  assignees,
  onClose,
  onLoaded,
}: {
  incidentId: string;
  assignees: IncidentAssignee[];
  onClose: () => void;
  onLoaded: (incident: IncidentListItem) => void;
}) {
  const t = useTranslations("LogisticsIncidents");
  const locale = useLocale();
  const [detail, setDetail] = useState<IncidentDetail | null>(null);
  const [failed, setFailed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<{ code: string; outdated: boolean } | null>(null);
  const [form, setForm] = useState<Form>(null);
  const [text, setText] = useState("");
  const [note, setNote] = useState("");
  const [documentId, setDocumentId] = useState("");
  const [assignee, setAssignee] = useState("");
  // One request key per distinct submission: pressing the button again after a network failure repeats the SAME key, so it cannot apply twice.
  const attempt = useRef<{ signature: string; key: string } | null>(null);
  const loadedRef = useRef(onLoaded);
  useEffect(() => {
    loadedRef.current = onLoaded;
  }, [onLoaded]);

  const load = useCallback(async () => {
    setFailed(false);
    try {
      const res = await fetch(`/api/orders/incidents/${incidentId}`, { cache: "no-store" });
      if (!res.ok) throw new Error("detail_failed");
      const body = (await res.json()) as IncidentDetail;
      setDetail(body);
      loadedRef.current(body.incident);
    } catch {
      setDetail(null);
      setFailed(true);
    }
  }, [incidentId]);

  useEffect(() => {
    void (async () => {
      await load();
    })();
  }, [load]);

  const close = (next: Form) => {
    setForm(next);
    setText("");
    setNote("");
    setDocumentId("");
    setProblem(null);
  };

  const evidenceItems = () => [
    ...(note.trim() ? [{ kind: "note", note: note.trim() }] : []),
    ...(documentId ? [{ kind: "order_document", ref_id: documentId }] : []),
  ];

  const send = async (action: IncidentAction, extra: Record<string, unknown>) => {
    if (!detail || busy) return;
    const payload = { action, ...(action === "evidence" ? {} : { expected_version: detail.incident.row_version }), ...extra };
    const signature = JSON.stringify(payload);
    if (attempt.current?.signature !== signature) attempt.current = { signature, key: crypto.randomUUID() };
    setBusy(true);
    setProblem(null);
    try {
      const res = await fetch(`/api/orders/incidents/${incidentId}/actions`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ ...payload, request_key: attempt.current.key }),
      });
      const body = (await res.json().catch(() => ({}))) as { error?: string };
      if (!res.ok) {
        const code = body.error && KNOWN_ERRORS.includes(body.error) ? body.error : "generic";
        // Never re-send by itself: the person looks at the fresh data and decides again.
        setProblem({ code, outdated: OUTDATED.includes(code) });
        return;
      }
      attempt.current = null;
      close(null);
      toast.success(t(`done.${action}`));
      await load();
    } catch {
      setProblem({ code: "network", outdated: false });
    } finally {
      setBusy(false);
    }
  };

  const incident = detail?.incident;
  const permissions = detail?.permissions;
  const evidenceByEvent = (eventId: string) => detail?.evidence.filter((e) => e.event_id === eventId) ?? [];

  const openFile = async (id: string) => {
    try {
      // the existing endpoint decides, with the caller's identity, whether this file may be opened
      const res = await fetch(`/api/orders/logistics/documents/${id}/url`, { cache: "no-store" });
      const body = (await res.json()) as { url?: string };
      if (!res.ok || !body.url) throw new Error("no_url");
      window.open(body.url, "_blank", "noopener,noreferrer");
    } catch {
      toast.error(t("fileUnavailable"));
    }
  };

  return (
    <aside role="dialog" aria-label={t("detailTitle")} className="fixed bottom-0 right-0 top-14 z-30 flex w-full flex-col border-l border-border bg-card shadow-xl sm:max-w-[440px]">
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

        {incident && permissions && (
          <>
            <section className="space-y-1">
              <p className="text-base font-semibold">{t(`typeNames.${incident.type_code}`)}</p>
              <p>
                <span className={`rounded-full px-2 py-0.5 text-[11px] font-medium ${STATUS_TONE[incident.status]}`}>{t(`status.${incident.status}`)}</span>
                <span className="ml-2 text-xs text-muted-foreground">
                  {t(`priority.${incident.priority}`)} · {t(`area.${incident.area}`)} · {incident.assignee_name ?? t("unassigned")}
                </span>
              </p>
              {incident.cause ? <p className="text-muted-foreground">{incident.cause}</p> : null}
              {incident.action ? <p>{t("plannedAction")}: {incident.action}</p> : null}
              {incident.resolution ? (
                <p className="rounded-lg bg-emerald-500/10 p-2">
                  {t("resolution")}: {incident.resolution}
                  <span className="block text-xs text-muted-foreground">{incident.resolved_by_name} · {incident.resolved_at ? limaDateTime(incident.resolved_at, locale) : ""}</span>
                </p>
              ) : null}
              <p className="text-xs text-muted-foreground">
                {t("colDetected")}: {limaDateTime(incident.detected_at, locale)} · {t("colUpdated")}: {limaDateTime(incident.updated_at, locale)}
              </p>
            </section>

            <section className="space-y-1">
              <h4 className="font-semibold">{t("orderTitle")}</h4>
              {detail.order ? (
                <>
                  <p>{detail.order.customer_name}</p>
                  <p className="text-muted-foreground">{detail.order.product} · S/ {detail.order.total.toFixed(2)} · {detail.order.destination}</p>
                  <p className="text-xs text-muted-foreground">{t("documentsShown", { count: detail.documents.length })}</p>
                  <Link href={`/confirmed-orders?order=${detail.order.id}`} className="text-primary underline">
                    {t("viewOrder", { ref: shortReference(detail.order.id) })}
                  </Link>
                </>
              ) : (
                <p className="text-muted-foreground">{incident.order_id ? t("orderNotVisible") : t("noOrder")}</p>
              )}
            </section>

            {problem && (
              <div role="alert" className="space-y-2 rounded-lg border border-amber-500/40 bg-amber-500/10 p-3">
                <p>{t(`errors.${problem.code}`)}</p>
                {problem.outdated && (
                  <Button size="sm" variant="outline" onClick={() => { close(null); void load(); }}>{t("refresh")}</Button>
                )}
              </div>
            )}

            <section className="space-y-2" aria-label={t("actionsTitle")}>
              <div className="flex flex-wrap gap-2">
                {permissions.take && <Button size="sm" disabled={busy} onClick={() => void send("take", {})}>{t("take")}</Button>}
                {permissions.resolve && <Button size="sm" variant="outline" disabled={busy} onClick={() => close("resolve")}>{t("resolve")}</Button>}
                {permissions.dismiss && <Button size="sm" variant="outline" disabled={busy} onClick={() => close("dismiss")}>{t("dismiss")}</Button>}
                {permissions.reopen && <Button size="sm" variant="outline" disabled={busy} onClick={() => close("reopen")}>{t("reopen")}</Button>}
                {permissions.evidence && <Button size="sm" variant="outline" disabled={busy} onClick={() => close("evidence")}>{t("addEvidence")}</Button>}
              </div>

              {permissions.assign && (
                <div className="flex gap-2">
                  <select aria-label={t("assignTo")} value={assignee} onChange={(e) => setAssignee(e.target.value)} className="h-8 flex-1 rounded-lg border border-input bg-card px-2 text-sm">
                    <option value="">{t("assignTo")}</option>
                    {assignees.map((a) => (
                      <option key={a.user_id} value={a.user_id}>{a.name} · {t(`area.${a.operational_role}`)}</option>
                    ))}
                  </select>
                  <Button size="sm" variant="outline" disabled={busy || !assignee} onClick={() => void send("assign", { assignee_user_id: assignee })}>{t("assign")}</Button>
                </div>
              )}

              {form && (
                <form
                  aria-label={t(form === "evidence" ? "addEvidence" : form)}
                  className="space-y-2 rounded-lg border border-border p-3"
                  onSubmit={(e) => {
                    e.preventDefault();
                    const items = evidenceItems();
                    if (form === "resolve") void send("resolve", { resolution: text.trim(), ...(items.length ? { evidence: items } : {}) });
                    else if (form === "reopen") void send("reopen", { reason: text.trim(), evidence: items });
                    else if (form === "dismiss") void send("dismiss", { reason: text.trim() });
                    else void send("evidence", { evidence: items });
                  }}
                >
                  {form !== "evidence" && (
                    <label className="block space-y-1">
                      <span className="text-xs text-muted-foreground">{t(form === "resolve" ? "resolutionLabel" : form === "dismiss" ? "dismissLabel" : "reasonLabel")}</span>
                      <Textarea value={text} maxLength={MAX_REASON} rows={3} onChange={(e) => setText(e.target.value)} />
                    </label>
                  )}
                  {form !== "dismiss" && (
                    <label className="block space-y-1">
                      <span className="text-xs text-muted-foreground">{t(form === "resolve" ? "evidenceNoteOptional" : "evidenceNote")}</span>
                      <Textarea value={note} maxLength={MAX_EVIDENCE_NOTE} rows={2} onChange={(e) => setNote(e.target.value)} />
                    </label>
                  )}
                  {form !== "dismiss" && detail.documents.length > 0 && (
                    <label className="block space-y-1">
                      <span className="text-xs text-muted-foreground">{t("evidenceDocument")}</span>
                      <select value={documentId} onChange={(e) => setDocumentId(e.target.value)} className="h-8 w-full rounded-lg border border-input bg-card px-2 text-sm">
                        <option value="">—</option>
                        {detail.documents.map((d) => (
                          <option key={d.id} value={d.id}>{t(`documentKind.${d.kind}`)} · {shortReference(d.id)} · {limaDateTime(d.created_at, locale)}</option>
                        ))}
                      </select>
                    </label>
                  )}
                  <div className="flex gap-2">
                    <Button
                      type="submit"
                      size="sm"
                      disabled={busy || (form !== "evidence" && !text.trim()) || (form !== "resolve" && form !== "dismiss" && evidenceItems().length === 0)}
                    >
                      {busy ? <Loader2 className="size-3.5 animate-spin" /> : null}
                      {t("confirm")}
                    </Button>
                    <Button type="button" size="sm" variant="ghost" onClick={() => close(null)}>{t("cancel")}</Button>
                  </div>
                </form>
              )}
            </section>

            <section className="space-y-2">
              <h4 className="font-semibold">{t("historyTitle")}</h4>
              <ol className="space-y-3 border-l border-border pl-3">
                {detail.events.map((event) => (
                  <li key={event.id} className="space-y-1">
                    <p>
                      <span className="font-medium">{t(`event.${event.event_type}`)}</span>
                      <span className="text-xs text-muted-foreground"> · {event.actor_name ?? t("system")} · {limaDateTime(event.created_at, locale)}</span>
                    </p>
                    {event.trigger ? <p className="text-xs text-muted-foreground">{t(`trigger.${event.trigger}`)}</p> : null}
                    {event.reason && event.actor_name ? <p>{event.reason}</p> : null}
                    {event.previous_resolution ? <p className="text-xs text-muted-foreground">{t("previousResolution")}: {event.previous_resolution}</p> : null}
                    {evidenceByEvent(event.id).map((item) => (
                      <p key={item.id} className="rounded bg-muted/50 px-2 py-1 text-xs">
                        {t(`evidenceKind.${item.kind}`)}
                        {item.note ? `: ${item.note}` : ""}
                        {item.ref_id ? ` (${shortReference(item.ref_id)})` : ""}
                        {item.kind === "order_document" && item.ref_id ? (
                          <button type="button" className="ml-2 text-primary underline" onClick={() => void openFile(item.ref_id as string)}>{t("viewFile")}</button>
                        ) : null}
                      </p>
                    ))}
                  </li>
                ))}
              </ol>
            </section>
          </>
        )}
      </div>
    </aside>
  );
}
