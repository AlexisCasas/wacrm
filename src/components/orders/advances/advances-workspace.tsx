"use client";

import { useCallback, useEffect, useState } from "react";
import { useTranslations } from "next-intl";

import { Button } from "@/components/ui/button";
import { api } from "@/components/orders/logistics/api";
import { AdvanceDecisionPanel } from "@/components/orders/advances/advance-decision-panel";
import { soles } from "@/components/orders/payments/api";
import { ADVANCE_FILTERS, type AdvanceFilter, type AdvanceRow } from "@/lib/orders/advances/types";

// D03 / D05 shared tray of advances for Logistics, Supervisor and Collections.

type Page = { items: AdvanceRow[]; next: string | null };

export function AdvancesWorkspace() {
  const t = useTranslations("Advances");
  const [filter, setFilter] = useState<AdvanceFilter>("open");
  const [items, setItems] = useState<AdvanceRow[]>([]);
  const [next, setNext] = useState<string | null>(null);
  const [state, setState] = useState<"loading" | "ready" | "unavailable">("loading");
  const [open, setOpen] = useState<string | null>(null);

  const load = useCallback(async (chosen: AdvanceFilter, after: string | null) => {
    const r = await api<Page>(`/api/orders/advances?filter=${chosen}${after ? `&after=${after}` : ""}`);
    if (!r.ok || !Array.isArray(r.body.items)) { setState("unavailable"); return; }
    setItems((current) => (after ? [...current, ...r.body.items] : r.body.items));
    setNext(r.body.next);
    setState("ready");
  }, []);
  useEffect(() => {
    let alive = true;
    void Promise.resolve().then(() => { if (alive) void load(filter, null); });
    return () => { alive = false; };
  }, [filter, load]);

  return (
    <section className="space-y-4" aria-labelledby="advances-title">
      <header className="space-y-1">
        <h2 id="advances-title" className="text-xl font-semibold text-foreground">{t("trayTitle")}</h2>
        <p className="text-sm text-muted-foreground">{t("trayHint")}</p>
      </header>
      <div className="flex flex-wrap gap-2" role="group" aria-label={t("filterLabel")}>
        {ADVANCE_FILTERS.map((value) => (
          <Button key={value} type="button" size="sm" variant={filter === value ? "default" : "outline"} aria-pressed={filter === value}
            onClick={() => { setOpen(null); setState("loading"); setFilter(value); }}>
            {t(`filter.${value}`)}
          </Button>
        ))}
      </div>
      {state === "unavailable" ? <p role="status" className="text-sm text-muted-foreground">{t("unavailable")}</p> : null}
      {state === "loading" ? <p role="status" className="text-sm text-muted-foreground">{t("loading")}</p> : null}
      {state === "ready" && items.length === 0 ? <p role="status" className="text-sm text-muted-foreground">{t("empty")}</p> : null}
      {state === "ready" ? (
        <ul className="space-y-2">
          {items.map((row) => (
            <li key={row.order_id} className="rounded-lg border border-border bg-card p-3 text-sm">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div>
                  <p className="font-medium text-foreground">{row.customer_name} · {row.product}</p>
                  <p className="text-xs text-muted-foreground">
                    {t(`context.${row.context}`)} · {t("money", { paid: soles(row.paid_confirmed), refunded: soles(row.refunded) })} ·{" "}
                    {row.decision === null ? t("decision.none") : row.decision === "yes"
                      ? t("decision.yesAmount", { amount: soles(row.planned_amount ?? 0) }) : t(`decision.${row.decision}`)}
                  </p>
                </div>
                <Button type="button" size="sm" variant="outline" aria-expanded={open === row.order_id}
                  onClick={() => setOpen((current) => (current === row.order_id ? null : row.order_id))}>
                  {open === row.order_id ? t("close") : t("manage")}
                </Button>
              </div>
              {open === row.order_id ? <div className="pt-2"><AdvanceDecisionPanel orderId={row.order_id} /></div> : null}
            </li>
          ))}
        </ul>
      ) : null}
      {state === "ready" && next ? <Button type="button" size="sm" variant="outline" onClick={() => void load(filter, next)}>{t("more")}</Button> : null}
    </section>
  );
}
