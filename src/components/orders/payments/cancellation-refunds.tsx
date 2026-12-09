"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { useLocale, useTranslations } from "next-intl";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { api, newRequestKey, postJson } from "@/components/orders/logistics/api";
import { limaDateTime } from "@/components/orders/logistics/shared";
import { soles } from "@/components/orders/payments/api";
import type { RefundSummary } from "@/lib/orders/payments/refunds";

// F3-03: what was returned to the customer OUTSIDE WACRM, with its proof. Renders nothing while the account has the feature off or the
// caller has no access. No control here moves money.

const EMPTY = { amount: "", method: "", operation_number: "", refunded_on: "", note: "" };
const FIELDS = ["amount", "method", "operation_number", "refunded_on", "note"] as const;

export function CancellationRefunds({ orderId, onChange }: { orderId: string; onChange?: () => void }) {
  const t = useTranslations("CancellationRefunds");
  const locale = useLocale();
  const base = `/api/orders/payments/orders/${orderId}/refunds`;
  const [data, setData] = useState<RefundSummary | null>(null);
  const [form, setForm] = useState(EMPTY);
  const [file, setFile] = useState<File | null>(null);
  const [busy, setBusy] = useState(false);
  const [voiding, setVoiding] = useState<string | null>(null);
  const [voidReason, setVoidReason] = useState("");
  const requestKey = useRef(newRequestKey());
  const fileInput = useRef<HTMLInputElement>(null);

  const load = useCallback(async () => {
    const r = await api<RefundSummary>(base);
    setData(r.ok && Array.isArray(r.body.refunds) ? r.body : null);
    onChange?.();
  }, [base, onChange]);
  useEffect(() => {
    let alive = true;
    void api<RefundSummary>(base).then((r) => {
      if (alive) setData(r.ok && Array.isArray(r.body.refunds) ? r.body : null);
    });
    return () => { alive = false; };
  }, [base]);

  if (!data) return null;
  const errText = (code: string) => (t.has(`err.${code}`) ? t(`err.${code}`) : t("err.generic"));
  // Any edit is a new intent; resending the same form keeps the key, so a retry never records twice.
  const change = (key: (typeof FIELDS)[number], value: string) => { requestKey.current = newRequestKey(); setForm((f) => ({ ...f, [key]: value })); };
  const valid = file !== null && FIELDS.every((k) => form[k].trim() !== "") && /^\d{1,8}([.,]\d{1,2})?$/.test(form.amount.trim());

  const record = async () => {
    if (!valid || !file) return;
    setBusy(true);
    const body = new FormData();
    body.set("file", file);
    body.set("request_key", requestKey.current);
    for (const k of FIELDS) body.set(k, form[k].trim());
    const r = await api(base, { method: "POST", body });
    setBusy(false);
    if (!r.ok) { toast.error(errText(String(r.body.error))); return; }
    toast.success(t("recordedToast"));
    requestKey.current = newRequestKey();
    setForm(EMPTY);
    setFile(null);
    if (fileInput.current) fileInput.current.value = "";
    await load();
  };

  const openProof = async (id: string) => {
    const r = await api<{ url?: string }>(`${base}/${id}`);
    if (!r.ok || !r.body.url) { toast.error(errText(String(r.body.error))); return; }
    window.open(r.body.url, "_blank", "noopener,noreferrer");
  };

  const voidRecord = async (id: string) => {
    setBusy(true);
    const r = await postJson(`${base}/${id}`, { reason: voidReason.trim() });
    setBusy(false);
    if (!r.ok) { toast.error(errText(String(r.body.error))); return; }
    setVoiding(null);
    setVoidReason("");
    await load();
  };

  return (
    <div className="space-y-2 border-t border-border pt-2" aria-label={t("title")} role="group">
      <p className="font-semibold text-foreground">{t("title")}</p>
      <p className="text-muted-foreground">{t("hint")}</p>
      <p className="text-foreground">{t("summary", { planned: soles(data.planned), recorded: soles(data.recorded), remaining: soles(data.remaining) })}</p>
      {data.blocked ? <p className="text-amber-300">{t(`blocked.${data.blocked}`)}</p> : null}
      <ul className="space-y-1.5">
        {data.refunds.map((refund) => (
          <li key={refund.id} className="rounded-md border border-border p-2">
            <p className={refund.voided ? "text-muted-foreground line-through" : "text-foreground"}>
              {soles(refund.amount)} · {refund.method} · {refund.operation_number} · {refund.refunded_on}
            </p>
            <p className="text-muted-foreground">{refund.note} · {refund.actor_name} · {limaDateTime(refund.created_at, locale)}</p>
            {refund.voided ? <p className="text-amber-300">{t("voided", { who: refund.voided.actor_name, reason: refund.voided.reason })}</p> : null}
            <div className="flex flex-wrap gap-2 pt-1">
              <Button type="button" size="sm" variant="outline" className="h-7 text-[11px]" onClick={() => void openProof(refund.id)}>{t("proof")}</Button>
              {data.can_void && !refund.voided && voiding !== refund.id ? (
                <Button type="button" size="sm" variant="ghost" className="h-7 text-[11px]" onClick={() => { setVoiding(refund.id); setVoidReason(""); }}>{t("void")}</Button>
              ) : null}
            </div>
            {voiding === refund.id ? (
              <form className="flex gap-2 pt-1" onSubmit={(e) => { e.preventDefault(); if (voidReason.trim()) void voidRecord(refund.id); }}>
                <Input value={voidReason} onChange={(e) => setVoidReason(e.target.value)} maxLength={300} aria-label={t("voidReason")} placeholder={t("voidReason")} className="h-7 text-xs" />
                <Button type="submit" size="sm" variant="outline" className="h-7 text-[11px]" disabled={busy || !voidReason.trim()}>{t("confirmVoid")}</Button>
              </form>
            ) : null}
          </li>
        ))}
      </ul>
      {data.can_record && data.remaining > 0 ? (
        <form className="grid grid-cols-2 gap-2" aria-label={t("record")} onSubmit={(e) => { e.preventDefault(); void record(); }}>
          {FIELDS.map((k) => (
            <label key={k} className={`space-y-1 text-[11px] text-muted-foreground ${k === "note" ? "col-span-2" : ""}`}>
              {t(`field.${k}`)}
              <Input type={k === "refunded_on" ? "date" : "text"} value={form[k]} onChange={(e) => change(k, e.target.value)}
                maxLength={k === "note" ? 300 : k === "operation_number" ? 60 : 40} inputMode={k === "amount" ? "decimal" : undefined} className="h-8 text-xs" />
            </label>
          ))}
          <label className="col-span-2 space-y-1 text-[11px] text-muted-foreground">
            {t("field.file")}
            <input ref={fileInput} type="file" accept="application/pdf,image/jpeg,image/png,image/webp" className="block w-full text-xs"
              onChange={(e) => { requestKey.current = newRequestKey(); setFile(e.target.files?.[0] ?? null); }} />
          </label>
          <Button type="submit" size="sm" className="col-span-2 h-8 text-xs" disabled={busy || !valid}>{t("record")}</Button>
        </form>
      ) : null}
    </div>
  );
}
