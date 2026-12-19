"use client";

import { useCallback, useEffect, useState } from "react";
import { BellOff, Loader2 } from "lucide-react";
import { useTranslations } from "next-intl";
import { toast } from "sonner";

/** «Detener seguimiento». Renders nothing unless this contact has a product follow-up running (accounts with lanes only). */
export function FollowUpStopButton({ contactId, refreshKey }: { contactId: string; refreshKey?: unknown }) {
  const t = useTranslations("Inbox.followUpStop");
  const [activeFor, setActiveFor] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const url = `/api/contacts/${contactId}/follow-up`;

  useEffect(() => {
    let cancelled = false;
    fetch(url)
      .then((r) => (r.ok ? r.json() : null))
      .then((body) => { if (!cancelled) setActiveFor(body?.active ? contactId : null); })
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

  if (activeFor !== contactId) return null;
  return (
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
  );
}
