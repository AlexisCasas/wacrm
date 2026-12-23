"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { useLocale, useTranslations } from "next-intl";
import { toast } from "sonner";
import { Loader2, PackageOpen, RefreshCw, Send, Upload } from "lucide-react";

import { Button } from "@/components/ui/button";
import { api, newRequestKey, postJson } from "@/components/orders/logistics/api";
import { limaDateTime } from "@/components/orders/logistics/shared";
import {
  PACKAGING_PHOTO_ACCEPT,
  PACKAGING_PHOTO_MAX_BYTES,
  type PackagingNoticeAttemptState,
  type PackagingNoticeView,
} from "@/lib/orders/logistics/packaging-notice-shared";

// "Embalaje" of a new Shalom order: an optional photo of the parcel, sent to the customer. The server decides whether the section exists for this
// order; nothing here touches the order's status or the logistics bars.

const TONE: Record<PackagingNoticeAttemptState, string> = {
  sending: "text-muted-foreground",
  accepted: "text-sky-300",
  delivered: "text-emerald-400",
  confirmed_by_person: "text-emerald-400",
  failed: "text-destructive",
  not_delivered: "text-destructive",
  uncertain: "text-amber-300",
};

export function PackagingNoticeSection({ orderId, revision }: { orderId: string; revision: string }) {
  const t = useTranslations("PackagingNotice");
  const locale = useLocale();
  const [view, setView] = useState<PackagingNoticeView | null>(null);
  const [busy, setBusy] = useState<null | "upload" | "send" | "resolve">(null);
  const fileInput = useRef<HTMLInputElement | null>(null);
  // One key per intent: a double click or a retry after a lost answer reuses it, so nothing is uploaded or sent twice.
  const sendKey = useRef<string | null>(null);
  const pendingUpload = useRef<{ file: File; key: string } | null>(null);
  // The button is disabled through state; this also stops the second click that lands before React re-renders.
  const running = useRef(false);
  const seq = useRef(0);
  const url = `/api/orders/logistics/orders/${orderId}/packaging-notice`;
  const errorText = (code?: string | null) => (code && t.has(`err.${code}`) ? t(`err.${code}`) : t("err.generic"));

  const load = useCallback(async () => {
    const mine = ++seq.current;
    const r = await api<PackagingNoticeView>(url);
    if (mine !== seq.current) return;
    setView(r.ok && typeof r.body?.visible === "boolean" ? r.body : null);
  }, [url]);

  useEffect(() => {
    const id = setTimeout(() => void load(), 0);
    return () => {
      clearTimeout(id);
      seq.current += 1;
    };
  }, [load, revision]);

  if (!view || !view.visible) return null;

  const run = async (kind: "upload" | "send" | "resolve", action: () => Promise<void>) => {
    if (running.current) return;
    running.current = true;
    setBusy(kind);
    try {
      await action();
      await load();
    } finally {
      running.current = false;
      setBusy(null);
    }
  };

  const upload = (file: File | undefined) => {
    if (!file) return;
    if (file.size > PACKAGING_PHOTO_MAX_BYTES) return void toast.error(errorText("photo_too_large"));
    void run("upload", async () => {
      if (pendingUpload.current?.file !== file) pendingUpload.current = { file, key: newRequestKey() };
      const form = new FormData();
      form.set("file", file);
      form.set("request_key", pendingUpload.current.key);
      const res = await fetch(`${url}/photo`, { method: "POST", body: form }).catch(() => null);
      const body = res ? ((await res.json().catch(() => ({}))) as { error?: string }) : {};
      if (!res?.ok) return void toast.error(errorText(body.error));
      pendingUpload.current = null;
      sendKey.current = null;
      toast.success(t("uploadedToast"));
    });
  };

  const send = () =>
    void run("send", async () => {
      sendKey.current ??= newRequestKey();
      const r = await postJson(url, { action: "send", request_key: sendKey.current });
      // A definitive answer closes the intent; a lost or server-error answer keeps the key so the retry cannot send twice.
      if (r.ok || (r.status >= 400 && r.status < 500) || r.status === 502) sendKey.current = null;
      if (r.ok) toast.success(t("acceptedToast"));
      else if (r.body.error === "send_uncertain") toast.warning(t("uncertainToast"));
      else toast.error(errorText(r.body.error));
    });

  const resolve = (noticeId: string, resolution: "confirmed_sent" | "confirmed_not_sent") => {
    if (!window.confirm(t(resolution === "confirmed_sent" ? "confirmSentAsk" : "confirmNotSentAsk"))) return;
    void run("resolve", async () => {
      const r = await postJson(url, { action: "resolve", notice_id: noticeId, resolution });
      if (!r.ok) toast.error(errorText(r.body.error));
    });
  };

  const uncertain = view.attempts.find((a) => a.state === "uncertain");
  const retrying = view.attempts.some((a) => a.state === "failed" || a.state === "not_delivered");

  return (
    <section className="space-y-3" aria-labelledby={`packaging-notice-${orderId}`}>
      <div>
        <h4 id={`packaging-notice-${orderId}`} className="flex items-center gap-2 text-sm font-semibold text-foreground">
          <PackageOpen className="size-4 text-muted-foreground" aria-hidden />
          {t("title")}
        </h4>
        <p className="mt-0.5 text-xs text-muted-foreground">{t("hint")}</p>
      </div>

      {view.refusal ? <p className="text-xs text-muted-foreground">{errorText(view.refusal)}</p> : null}
      {!view.refusal && view.send_problem ? (
        <p className="text-xs text-amber-300" role="status">{errorText(view.send_problem)}</p>
      ) : null}

      {view.photo ? (
        <div className="space-y-1.5 rounded-lg border border-border p-2">
          {view.photo.url ? (
            // eslint-disable-next-line @next/next/no-img-element
            <img src={view.photo.url} alt={t("photoAlt")} className="max-h-48 w-full rounded object-contain" />
          ) : null}
          <p className="text-[11px] text-muted-foreground">
            {t("uploadedBy", { name: view.photo.uploaded_by_name, date: limaDateTime(view.photo.created_at, locale) })}
          </p>
          <p className="text-[11px] text-muted-foreground">{t("chatNote")}</p>
        </div>
      ) : null}

      <div className="flex flex-wrap gap-2">
        {view.can_upload ? (
          <>
            <input
              ref={fileInput}
              type="file"
              accept={PACKAGING_PHOTO_ACCEPT}
              className="sr-only"
              aria-label={t("upload")}
              onChange={(e) => {
                upload(e.target.files?.[0]);
                e.target.value = "";
              }}
            />
            <Button type="button" size="sm" variant="outline" className="h-7 gap-1 text-[11px]" disabled={busy !== null} onClick={() => fileInput.current?.click()}>
              {busy === "upload" ? <Loader2 className="size-3 animate-spin" /> : <Upload className="size-3" aria-hidden />}
              {view.photo ? t("replace") : t("upload")}
            </Button>
          </>
        ) : null}
        {view.can_send ? (
          <Button type="button" size="sm" className="h-7 gap-1 text-[11px]" disabled={busy !== null} onClick={send}>
            {busy === "send" ? <Loader2 className="size-3 animate-spin" /> : <Send className="size-3" aria-hidden />}
            {retrying ? t("retry") : t("send")}
          </Button>
        ) : null}
        {view.attempts.length > 0 || view.send_problem ? (
          <Button type="button" size="sm" variant="ghost" className="h-7 gap-1 text-[11px] text-muted-foreground" disabled={busy !== null} onClick={() => void load()}>
            <RefreshCw className="size-3" aria-hidden />
            {t("refreshButton")}
          </Button>
        ) : null}
      </div>
      {view.can_upload ? <p className="text-[11px] text-muted-foreground">{t("fileHint")}</p> : null}

      {uncertain ? (
        <div className="space-y-2 rounded-lg border border-amber-500/30 bg-amber-500/10 p-3" role="alert">
          <p className="text-xs text-amber-200/90">{t("uncertainBody")}</p>
          <div className="flex flex-wrap gap-2">
            <Button type="button" size="sm" variant="outline" className="h-7 text-[11px]" disabled={busy !== null} onClick={() => resolve(uncertain.id, "confirmed_sent")}>
              {t("confirmedSent")}
            </Button>
            <Button type="button" size="sm" variant="outline" className="h-7 text-[11px]" disabled={busy !== null} onClick={() => resolve(uncertain.id, "confirmed_not_sent")}>
              {t("confirmedNotSent")}
            </Button>
          </div>
        </div>
      ) : null}

      {view.attempts.length > 0 ? (
        <ol className="space-y-1.5" aria-label={t("history")}>
          {view.attempts.map((a) => (
            <li key={a.id} className="text-[11px] leading-snug">
              <p className={`font-medium ${TONE[a.state]}`}>{t(`state.${a.state}`)}</p>
              {a.error_code === "window_closed" ? <p className="text-destructive">{errorText("window_closed")}</p> : null}
              <p className="text-muted-foreground">
                {t("attempt", { n: a.attempt, name: a.actor_name, date: limaDateTime(a.created_at, locale) })}
                {a.resolved_by_name ? ` · ${t("resolvedBy", { name: a.resolved_by_name })}` : ""}
              </p>
            </li>
          ))}
        </ol>
      ) : null}
    </section>
  );
}
