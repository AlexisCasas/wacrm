"use client";

import { useCallback, useEffect, useState } from "react";
import { AlertTriangle, BellOff, Loader2 } from "lucide-react";
import { useTranslations } from "next-intl";
import { toast } from "sonner";

/** «Detener seguimiento». Renders nothing unless this contact has a product follow-up running (accounts with lanes only). */
export function FollowUpStopButton({ contactId, refreshKey }: { contactId: string; refreshKey?: unknown }) {
  const t = useTranslations("Inbox.followUpStop");
  const [activeFor, setActiveFor] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [reminderFor, setReminderFor] = useState<string | null>(null);
  const [ambiguous, setAmbiguous] = useState<{ contactId: string; count: number } | null>(null);
  const [review, setReview] = useState<{ contactId: string; count: number; reasons: string } | null>(null);
  const url = `/api/contacts/${contactId}/follow-up`;

  useEffect(() => {
    let cancelled = false;
    fetch(url)
      .then((r) => (r.ok ? r.json() : null))
      .then((body) => { if (!cancelled) { setAmbiguous({ contactId, count: body?.ambiguous ?? 0 }); setActiveFor(body?.active ? contactId : null); setReview({ contactId, count: body?.review ?? 0, reasons: ((body?.held ?? []) as Array<{ stage: string; review_reason: string; created_at: string }>).map((h) => `${new Date(h.created_at).toLocaleString()} · ${h.stage}: ${h.review_reason}`).join("\n") }); setReminderFor(body?.reminder ? contactId : null); } })
      .catch(() => { if (!cancelled) setActiveFor(null); });
    return () => { cancelled = true; };
  }, [url, contactId, refreshKey]);

  const stop = useCallback(async () => {
    setBusy(true);
    try {
      const response = await fetch(url, { method: "POST" });
      if (!response.ok) throw new Error();
      setActiveFor(null);
      toast.success(t("stopped"));
    } catch {
      toast.error(t("failed"));
    } finally {
      setBusy(false);
    }
  }, [url, t]);

  const stopReminder = async () => {
    const response = await fetch(url, { method: "POST", body: JSON.stringify({ action: "stop_reminder" }) }).catch(() => null);
    if (response?.ok) { setReminderFor(null); toast.success(t("reminderStopped")); }
    else toast.error(t("failed"));
  };

  const seen = async () => {
    const response = await fetch(url, { method: "POST", body: JSON.stringify({ action: "review_seen" }) }).catch(() => null);
    if (response?.ok) setReview(null);
    else toast.error(t("failed"));
  };

  const pending = review?.contactId === contactId ? review.count : 0;
  const warning = pending > 0 && (
    <button type="button" onClick={seen} title={`${t("reviewHint")}\n${review?.reasons ?? ""}`} className="inline-flex h-7 items-center gap-1 rounded-md px-2 text-xs text-amber-600 hover:bg-muted">
      <AlertTriangle className="h-3.5 w-3.5" />
      {t("review", { count: pending })}
    </button>
  );
  const unattributed = ambiguous?.contactId === contactId ? ambiguous.count : 0;
  const ambiguousNotice = unattributed > 0 && (
    <span title={t("ambiguousHint")} className="inline-flex h-7 items-center gap-1 rounded-md px-2 text-xs text-amber-600">
      <AlertTriangle className="h-3.5 w-3.5" />
      {t("ambiguous", { count: unattributed })}
    </span>
  );
  const reminder = reminderFor === contactId && (
    <button type="button" onClick={stopReminder} title={t("stopReminder")} className="inline-flex h-7 items-center gap-1 rounded-md px-2 text-xs text-muted-foreground hover:bg-muted hover:text-foreground">
      <BellOff className="h-3.5 w-3.5" />
      <span className="hidden sm:inline">{t("stopReminder")}</span>
    </button>
  );
  if (activeFor !== contactId) return warning || reminder || ambiguousNotice ? <>{ambiguousNotice}{warning}{reminder}</> : null;
  return (
    <>
    {ambiguousNotice}
    {warning}
    {reminder}
    <button
      type="button"
      onClick={stop}
      disabled={busy}
      title={t("label")}
      className="inline-flex h-7 items-center justify-center gap-1 rounded-md px-2 text-xs text-muted-foreground transition-colors hover:bg-muted hover:text-foreground disabled:opacity-50"
    >
      {busy ? <Loader2 className="h-3.5 w-3.5 animate-spin" /> : <BellOff className="h-3.5 w-3.5" />}
      <span className="hidden sm:inline">{t("label")}</span>
    </button>
    </>
  );
}
