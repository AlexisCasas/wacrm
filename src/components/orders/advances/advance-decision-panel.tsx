"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { useLocale, useTranslations } from "next-intl";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { api, newRequestKey, postJson } from "@/components/orders/logistics/api";
import { limaDateTime } from "@/components/orders/logistics/shared";
import { CancellationRefunds } from "@/components/orders/payments/cancellation-refunds";
import { soles } from "@/components/orders/payments/api";
import type { AdvanceDecision, AdvanceDetail } from "@/lib/orders/advances/types";

// D03: the decision about the advance (planned) next to the refunds actually made. Renders nothing while the account has the
// feature off or the caller has no access. No control here moves money or authorises keeping it.

const CHOICES: AdvanceDecision[] = ["yes", "no", "pending"];

export function AdvanceDecisionPanel({ orderId }: { orderId: string }) {
  const t = useTranslations("Advances");
  const locale = useLocale();
  const base = `/api/orders/advances/${orderId}`;
  const [data, setData] = useState<AdvanceDetail | null>(null);
  const [choice, setChoice] = useState<AdvanceDecision | "">("");
  const [amount, setAmount] = useState("");
  const [reason, setReason] = useState("");
  const [support, setSupport] = useState("");
  const [busy, setBusy] = useState(false);
  // bumped after a new decision so the refunds block reads the new plan
  const [revision, setRevision] = useState(0);
  const requestKey = useRef(newRequestKey());

  const load = useCallback(async () => {
    const r = await api<AdvanceDetail>(base);
    setData(r.ok && r.body.advance ? r.body : null);
  }, [base]);
  useEffect(() => {
    let alive = true;
    void api<AdvanceDetail>(base).then((r) => {
      if (alive) setData(r.ok && r.body.advance ? r.body : null);
    });
    return () => { alive = false; };
  }, [base]);

  if (!data) return null;
  const { advance, history } = data;
  const touched = () => { requestKey.current = newRequestKey(); };
  const amountOk = choice !== "yes" || /^\d{1,8}([.,]\d{1,2})?$/.test(amount.trim());
  const valid = choice !== "" && reason.trim() !== "" && amountOk && (choice !== "no" || support.trim() !== "");
  const describe = (decision: AdvanceDecision | null, planned: number | null) =>
    decision === null ? t("decision.none") : decision === "yes" ? t("decision.yesAmount", { amount: soles(planned ?? 0) }) : t(`decision.${decision}`);

  const save = async () => {
    if (!valid) return;
    setBusy(true);
    const r = await postJson(base, {
      request_key: requestKey.current, expected_version: advance.version, decision: choice,
      planned_amount: choice === "yes" ? amount.trim() : "", reason: reason.trim(), support: support.trim(),
    });
    setBusy(false);
    if (!r.ok) {
      const code = String(r.body.error);
      toast.error(t.has(`err.${code}`) ? t(`err.${code}`) : t("err.generic"));
      if (code === "stale_version") await load();
      return;
    }
    toast.success(t("savedToast"));
    touched();
    setChoice(""); setAmount(""); setReason(""); setSupport("");
    await load();
    setRevision((n) => n + 1);
  };

  return (
    <div className="space-y-2 border-t border-border pt-2 text-xs" role="group" aria-label={t("title")}>
      <p className="font-semibold text-foreground">{t("title")}</p>
      <p className="text-muted-foreground">{t("hint")}</p>
      <p className="text-foreground">{t("money", { paid: soles(advance.paid_confirmed), refunded: soles(advance.refunded) })}</p>
      <p className="font-medium text-foreground" data-testid="advance-current">{describe(advance.decision, advance.planned_amount)}</p>
      {advance.unconfirmed > 0 ? <p className="text-amber-300">{t("unconfirmed", { count: advance.unconfirmed })}</p> : null}
      {advance.decision === "no" && advance.paid_confirmed > 0 ? <p className="text-amber-300">{t("retentionPending")}</p> : null}
      {advance.decision === "pending" ? <p className="text-amber-300">{t("pendingKeepsOpen")}</p> : null}

      <form className="space-y-2" aria-label={t("save")} onSubmit={(e) => { e.preventDefault(); void save(); }}>
        <fieldset className="flex flex-wrap gap-3">
          <legend className="sr-only">{t("title")}</legend>
          {CHOICES.map((value) => (
            <label key={value} className="flex items-center gap-1.5 text-foreground">
              <input type="radio" name={`advance-${orderId}`} value={value} checked={choice === value} onChange={() => { touched(); setChoice(value); }} />
              {t(`choice.${value}`)}
            </label>
          ))}
        </fieldset>
        {choice === "yes" ? (
          <label className="block space-y-1 text-[11px] text-muted-foreground">
            {t("field.amount")}
            <Input value={amount} onChange={(e) => { touched(); setAmount(e.target.value); }} inputMode="decimal" maxLength={11} className="h-8 text-xs" />
          </label>
        ) : null}
        <label className="block space-y-1 text-[11px] text-muted-foreground">
          {advance.version > 0 ? t("field.correctionReason") : t("field.reason")}
          <Input value={reason} onChange={(e) => { touched(); setReason(e.target.value); }} maxLength={500} className="h-8 text-xs" />
        </label>
        <label className="block space-y-1 text-[11px] text-muted-foreground">
          {choice === "no" ? t("field.supportRequired") : t("field.support")}
          <Input value={support} onChange={(e) => { touched(); setSupport(e.target.value); }} maxLength={1000} className="h-8 text-xs" />
        </label>
        <Button type="submit" size="sm" className="h-8 text-xs" disabled={busy || !valid}>{t("save")}</Button>
      </form>

      {history.length > 0 ? (
        <details>
          <summary className="cursor-pointer text-muted-foreground">{t("history", { count: history.length })}</summary>
          <ul className="space-y-1.5 pt-1">
            {history.map((h) => (
              <li key={h.version} className="rounded-md border border-border p-2">
                <p className="text-foreground">{describe(h.previous_decision, h.previous_amount)} → {describe(h.decision, h.planned_amount)}</p>
                <p className="text-muted-foreground">{h.reason}{h.support ? ` · ${h.support}` : ""}</p>
                <p className="text-muted-foreground">{h.actor_name} · {t(`area.${h.actor_area}`)} · {limaDateTime(h.created_at, locale)}</p>
              </li>
            ))}
          </ul>
        </details>
      ) : null}

      <CancellationRefunds key={revision} orderId={orderId} onChange={load} />
    </div>
  );
}
