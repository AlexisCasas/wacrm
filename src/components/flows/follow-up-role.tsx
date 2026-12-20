"use client";

import { useEffect, useState } from "react";
import { useTranslations } from "next-intl";
import { toast } from "sonner";

/** Follow-up lanes: shows how this flow is classified and lets a person mark it as the payment reminder. Hidden unless set up. */
export function FollowUpRole({ flowId }: { flowId: string }) {
  const t = useTranslations("Flows.followUpRole");
  const [role, setRole] = useState<{ flowId: string; automatic: "product" | "destination" | null; paymentReminder: boolean } | null>(null);
  const [saving, setSaving] = useState(false);
  const url = `/api/flows/${flowId}/followup-role`;

  useEffect(() => {
    let cancelled = false;
    fetch(url)
      .then((r) => (r.ok ? r.json() : null))
      .then((body) => { if (!cancelled) setRole(body?.available ? { flowId, automatic: body.automatic, paymentReminder: body.paymentReminder } : null); })
      .catch(() => { if (!cancelled) setRole(null); });
    return () => { cancelled = true; };
  }, [url, flowId]);

  if (!role || role.flowId !== flowId) return null;
  const toggle = async (paymentReminder: boolean) => {
    setSaving(true);
    const response = await fetch(url, { method: "PUT", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ paymentReminder }) }).catch(() => null);
    if (response?.ok) setRole({ ...role, paymentReminder });
    else toast.error(t("failed"));
    setSaving(false);
  };
  return (
    <div className="flex flex-wrap items-center gap-x-4 gap-y-1 px-6 pt-2 text-xs text-muted-foreground">
      <span>{t("automatic", { kind: t(role.automatic ?? "other") })}</span>
      <label className="inline-flex items-center gap-1.5">
        <input type="checkbox" checked={role.paymentReminder} disabled={saving} onChange={(e) => toggle(e.target.checked)} />
        {t("paymentReminder")}
      </label>
    </div>
  );
}
