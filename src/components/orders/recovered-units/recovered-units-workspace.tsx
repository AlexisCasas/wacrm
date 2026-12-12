"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { useLocale, useTranslations } from "next-intl";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { api, newRequestKey, postJson } from "@/components/orders/logistics/api";
import { limaDateTime } from "@/components/orders/logistics/shared";
import { soles } from "@/components/orders/payments/api";
import { EXPENSE_CONCEPTS, type CaseLedger, type LinkableOrder, type RecoveredUnitRow, type RecoveredUnitsPage, type ViewerArea } from "@/lib/orders/recovered-units/types";

// D04: returned parcels -> verified -> held -> proposal. There is deliberately no button that sells.

const URL_BASE = "/api/orders/non-pickup/units";

const pieceKey = (row: RecoveredUnitRow) => `${row.case_id}:${row.line_number}:${row.item_index}`;

export function RecoveredUnitsWorkspace() {
  const t = useTranslations("RecoveredUnits");
  const [items, setItems] = useState<RecoveredUnitRow[]>([]);
  const [next, setNext] = useState<string | null>(null);
  const [area, setArea] = useState<ViewerArea>("collections");
  const [state, setState] = useState<"loading" | "ready" | "unavailable">("loading");
  const [open, setOpen] = useState<string | null>(null);

  const load = useCallback(async (after: string | null) => {
    const r = await api<RecoveredUnitsPage>(`${URL_BASE}${after ? `?after=${after}` : ""}`);
    if (!r.ok || !Array.isArray(r.body.items)) { setState("unavailable"); return; }
    setItems((current) => (after ? [...current, ...r.body.items] : r.body.items));
    setNext(r.body.next);
    setArea(r.body.viewer_area);
    setState("ready");
  }, []);
  useEffect(() => {
    let alive = true;
    void Promise.resolve().then(() => { if (alive) void load(null); });
    return () => { alive = false; };
  }, [load]);

  return (
    <section className="space-y-4" aria-labelledby="recovered-units-title">
      <header className="space-y-1">
        <h2 id="recovered-units-title" className="text-xl font-semibold text-foreground">{t("title")}</h2>
        <p className="text-sm text-muted-foreground">{t("hint")}</p>
        <p className="text-sm text-amber-300">{t("noSale")}</p>
      </header>
      {state !== "ready" ? <p role="status" className="text-sm text-muted-foreground">{t(state)}</p> : null}
      {state === "ready" && items.length === 0 ? <p role="status" className="text-sm text-muted-foreground">{t("empty")}</p> : null}
      <ul className="space-y-2">
        {items.map((row) => (
          <li key={pieceKey(row)} className="rounded-lg border border-border bg-card p-3 text-sm">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div>
                <p className="font-medium text-foreground">
                  {row.customer_name} · {row.product}
                  {row.line_quantity > 1 ? ` · ${t("pieceOf", { index: row.item_index, total: row.line_quantity })}` : ""}
                </p>
                <p className="text-xs text-muted-foreground">{t(`stage.${row.stage}`)} · {t("originalPrice", { price: soles(row.original_price) })}</p>
              </div>
              <Button type="button" size="sm" variant="outline" aria-expanded={open === pieceKey(row)}
                onClick={() => setOpen((current) => (current === pieceKey(row) ? null : pieceKey(row)))}>
                {open === pieceKey(row) ? t("close") : t("manage")}
              </Button>
            </div>
            {open === pieceKey(row) ? <UnitDetail key={row.row_version} row={row} area={area} onDone={() => load(null)} /> : null}
          </li>
        ))}
      </ul>
      {state === "ready" && next ? <Button type="button" size="sm" variant="outline" onClick={() => void load(next)}>{t("more")}</Button> : null}
    </section>
  );
}

function UnitDetail({ row, area, onDone }: { row: RecoveredUnitRow; area: ViewerArea; onDone: () => Promise<void> }) {
  const t = useTranslations("RecoveredUnits");
  const locale = useLocale();
  const [reason, setReason] = useState("");
  const [matches, setMatches] = useState<"" | "yes" | "no">("");
  const [condition, setCondition] = useState("");
  const [heldFor, setHeldFor] = useState("");
  const [hours, setHours] = useState("24");
  const [price, setPrice] = useState(row.proposal ? String(row.proposal.negotiated_price) : "");
  const [concept, setConcept] = useState("");
  const [amount, setAmount] = useState("");
  const [expenses, setExpenses] = useState(() => (row.proposal?.expenses ?? []).map((e) => ({ concept: e.concept, amount: String(e.amount) })));
  const [search, setSearch] = useState("");
  const [orders, setOrders] = useState<LinkableOrder[]>([]);
  const [newOrder, setNewOrder] = useState(row.proposal?.new_order_id ?? "");
  const [busy, setBusy] = useState(false);
  const requestKey = useRef(newRequestKey());

  const send = async (payload: Record<string, unknown>) => {
    setBusy(true);
    const r = await postJson(URL_BASE, { ...payload, request_key: requestKey.current, expected_version: row.row_version, reason: reason.trim() });
    setBusy(false);
    // a different intent gets a different key; resending the same one is safe
    requestKey.current = newRequestKey();
    if (!r.ok) {
      const code = String(r.body.error);
      toast.error(t.has(`err.${code}`) ? t(`err.${code}`) : t("err.generic"));
      if (code === "stale_version") await onDone();
      return;
    }
    toast.success(t("savedToast"));
    await onDone();
  };

  const canVerify = area === "logistics" && row.stage !== "reserved" && row.stage !== "resold";
  const canHold = (area === "logistics" || area === "supervisor") && row.unit_id !== null;
  const hasReason = reason.trim() !== "";
  const priceOk = /^\d{1,8}([.,]\d{1,2})?$/.test(price.trim());

  const find = async () => {
    const r = await api<{ orders?: LinkableOrder[] }>(`${URL_BASE}/orders?q=${encodeURIComponent(search.trim())}`);
    setOrders(r.ok ? (r.body.orders ?? []).filter((o) => o.id !== row.order_id) : []);
  };

  return (
    <div className="space-y-3 border-t border-border pt-3 text-xs">
      <div>
        <p className="font-medium text-foreground">{t("blockersTitle")}</p>
        <ul className="list-disc pl-4 text-amber-300">
          {row.blockers.map((b) => <li key={b}>{t.has(`blocker.${b}`) ? t(`blocker.${b}`) : b}</li>)}
        </ul>
      </div>
      <CaseLedgerPanel caseId={row.case_id} area={area} onChanged={onDone} />
      {row.held_for && row.expires_at ? <p className="text-foreground">{t("heldFor", { who: row.held_for, until: limaDateTime(row.expires_at, locale) })}</p> : null}
      <label className="block space-y-1 text-muted-foreground">
        {t("field.reason")}
        <Input value={reason} onChange={(e) => setReason(e.target.value)} maxLength={500} className="h-8 text-xs" />
      </label>

      {canVerify ? (
        <div className="flex flex-wrap items-end gap-2" role="group" aria-label={t("verify")}>
          <label className="space-y-1 text-muted-foreground">
            {t("field.matches")}
            <select value={matches} onChange={(e) => setMatches(e.target.value as "" | "yes" | "no")} className="block h-8 rounded-md border border-border bg-background px-2">
              <option value="">—</option><option value="yes">{t("yes")}</option><option value="no">{t("no")}</option>
            </select>
          </label>
          <label className="space-y-1 text-muted-foreground">
            {t("field.condition")}
            <select value={condition} onChange={(e) => setCondition(e.target.value)} className="block h-8 rounded-md border border-border bg-background px-2">
              <option value="">—</option>
              {["intact", "damaged", "incomplete"].map((c) => <option key={c} value={c}>{t(`condition.${c}`)}</option>)}
            </select>
          </label>
          <Button type="button" size="sm" disabled={busy || !hasReason || !matches || !condition}
            onClick={() => void send({ action: "verify", case_id: row.case_id, line_number: row.line_number, item_index: row.item_index, product_matches: matches === "yes", condition })}>
            {t("verify")}
          </Button>
        </div>
      ) : null}

      {canHold && row.stage === "available" ? (
        <div className="flex flex-wrap items-end gap-2" role="group" aria-label={t("reserve")}>
          <label className="space-y-1 text-muted-foreground">
            {t("field.heldFor")}
            <Input value={heldFor} onChange={(e) => setHeldFor(e.target.value)} maxLength={120} className="h-8 text-xs" />
          </label>
          <label className="space-y-1 text-muted-foreground">
            {t("field.hours")}
            <Input value={hours} onChange={(e) => setHours(e.target.value)} inputMode="numeric" maxLength={3} className="h-8 w-20 text-xs" />
          </label>
          <Button type="button" size="sm" disabled={busy || !hasReason || !heldFor.trim() || !/^\d{1,3}$/.test(hours) || Number(hours) < 1 || Number(hours) > 168}
            onClick={() => void send({ action: "reserve", unit_id: row.unit_id, held_for: heldFor.trim(), hours: Number(hours) })}>
            {t("reserve")}
          </Button>
        </div>
      ) : null}

      {row.stage === "reserved" ? (
        <div className="space-y-2" role="group" aria-label={t("proposal")}>
          <p className="font-medium text-foreground">{t("proposal")}</p>
          <label className="block space-y-1 text-muted-foreground">
            {t("field.price")}
            <Input value={price} onChange={(e) => setPrice(e.target.value)} inputMode="decimal" maxLength={11} className="h-8 text-xs" />
          </label>
          <ul className="space-y-1">
            {expenses.map((e, i) => (
              <li key={`${e.concept}-${i}`} className="flex items-center gap-2 text-foreground">
                {e.concept} · {soles(Number(e.amount.replace(",", ".")))}
                <Button type="button" size="sm" variant="ghost" className="h-6" onClick={() => setExpenses((list) => list.filter((_, n) => n !== i))}>{t("remove")}</Button>
              </li>
            ))}
          </ul>
          <div className="flex flex-wrap items-end gap-2">
            <label className="space-y-1 text-muted-foreground">
              {t("field.concept")}
              <Input value={concept} onChange={(e) => setConcept(e.target.value)} maxLength={80} className="h-8 text-xs" />
            </label>
            <label className="space-y-1 text-muted-foreground">
              {t("field.amount")}
              <Input value={amount} onChange={(e) => setAmount(e.target.value)} inputMode="decimal" maxLength={11} className="h-8 w-28 text-xs" />
            </label>
            <Button type="button" size="sm" variant="outline" disabled={!concept.trim() || !/^\d{1,8}([.,]\d{1,2})?$/.test(amount.trim()) || expenses.length >= 20}
              onClick={() => { setExpenses((list) => [...list, { concept: concept.trim(), amount: amount.trim() }]); setConcept(""); setAmount(""); }}>
              {t("addExpense")}
            </Button>
          </div>
          <div className="flex flex-wrap items-end gap-2">
            <label className="space-y-1 text-muted-foreground">
              {t("field.search")}
              <Input value={search} onChange={(e) => setSearch(e.target.value)} maxLength={80} className="h-8 text-xs" />
            </label>
            <Button type="button" size="sm" variant="outline" disabled={search.trim().length < 3} onClick={() => void find()}>{t("search")}</Button>
          </div>
          {orders.map((o) => (
            <label key={o.id} className="flex items-center gap-2 text-foreground">
              <input type="radio" name={`order-${pieceKey(row)}`} checked={newOrder === o.id} onChange={() => setNewOrder(o.id)} />
              {o.customer_name} · {o.product} · {soles(o.price)}
            </label>
          ))}
          <p className="text-muted-foreground">{newOrder ? t("linked", { id: newOrder.slice(0, 8) }) : t("notLinked")}</p>
          <div className="flex flex-wrap gap-2">
            <Button type="button" size="sm" disabled={busy || !hasReason || !priceOk}
              onClick={() => void send({ action: "propose", unit_id: row.unit_id, negotiated_price: price.trim(), expenses, new_order_id: newOrder })}>
              {t("saveProposal")}
            </Button>
            {canHold ? (
              <Button type="button" size="sm" variant="outline" disabled={busy || !hasReason} onClick={() => void send({ action: "release", unit_id: row.unit_id })}>
                {t("release")}
              </Button>
            ) : null}
          </div>
        </div>
      ) : null}
    </div>
  );
}

// Money kept apart, the days since the verified arrival, and whether the original customer came back. Records only.
function CaseLedgerPanel({ caseId, area, onChanged }: { caseId: string; area: ViewerArea; onChanged: () => Promise<void> }) {
  const t = useTranslations("RecoveredUnits");
  const locale = useLocale();
  const [ledger, setLedger] = useState<CaseLedger | null>(null);
  const [note, setNote] = useState("");
  const [concept, setConcept] = useState("");
  const [amount, setAmount] = useState("");
  const [spentOn, setSpentOn] = useState("");
  const [reference, setReference] = useState("");
  const [busy, setBusy] = useState(false);

  const load = useCallback(async () => {
    const r = await api<CaseLedger>(`${URL_BASE}/ledger?case_id=${caseId}`);
    setLedger(r.ok ? r.body : null);
  }, [caseId]);
  useEffect(() => {
    let alive = true;
    void Promise.resolve().then(() => { if (alive) void load(); });
    return () => { alive = false; };
  }, [load]);

  const record = async (payload: Record<string, unknown>) => {
    setBusy(true);
    const r = await postJson(URL_BASE, { ...payload, request_key: newRequestKey() });
    setBusy(false);
    if (!r.ok) {
      const code = String(r.body.error);
      toast.error(t.has(`err.${code}`) ? t(`err.${code}`) : t("err.generic"));
      return false;
    }
    toast.success(t("savedToast"));
    await load();
    await onChanged();
    return true;
  };

  if (!ledger) return null;
  const advance = ledger.advance
    ? `${t(`ledger.advanceValue.${ledger.advance.decision}`)}${ledger.advance.planned_amount === null ? "" : ` · ${soles(Number(ledger.advance.planned_amount))}`}`
    : t("ledger.undecided");

  return (
    <section aria-label={t("ledger.title")} className="space-y-2 rounded-md border border-border p-2">
      <p className="font-medium text-foreground">{t("ledger.title")}</p>
      <p className="text-foreground">{ledger.days_since_arrival !== null && <>{t("ledger.arrival", { days: ledger.days_since_arrival })} · </>}{t(`ledger.milestone.${ledger.milestone}`)}</p>
      <ul className="text-muted-foreground">
        <li>{t("ledger.paid", { amount: soles(ledger.paid_confirmed), count: ledger.payments_unconfirmed })}</li>
        <li>{t("ledger.advance", { value: advance })}</li>
        <li>{t("ledger.refunded", { amount: soles(ledger.refunded) })}</li>
        <li>{t("ledger.expensesTotal", { amount: soles(ledger.expenses_total) })}</li>
      </ul>
      {ledger.expenses.map((e) => (
        <p key={e.id} className="flex flex-wrap items-center gap-2 text-foreground">
          <span className={e.void_reason ? "line-through" : ""}>{t(`ledger.concept.${e.concept}`)} · {soles(e.amount)} · {e.spent_on} · {e.reference} · {e.actor_name}</span>
          {!e.void_reason && area === "supervisor" ? (
            <Button type="button" size="sm" variant="ghost" className="h-6" disabled={busy || !note.trim()}
              onClick={() => void record({ action: "void_expense", expense_id: e.id, reason: note.trim() })}>{t("ledger.void")}</Button>
          ) : null}
        </p>
      ))}
      <div className="flex flex-wrap items-end gap-2" role="group" aria-label={t("ledger.addExpense")}>
        <label className="space-y-1 text-muted-foreground">
          {t("ledger.expenseKind")}
          <select value={concept} onChange={(e) => setConcept(e.target.value)} className="block h-8 rounded-md border border-border bg-background px-2">
            <option value="">—</option>
            {EXPENSE_CONCEPTS.map((c) => <option key={c} value={c}>{t(`ledger.concept.${c}`)}</option>)}
          </select>
        </label>
        <label className="space-y-1 text-muted-foreground">
          {t("ledger.expenseAmount")}
          <Input value={amount} onChange={(e) => setAmount(e.target.value)} inputMode="decimal" maxLength={11} className="h-8 w-24 text-xs" />
        </label>
        <label className="space-y-1 text-muted-foreground">
          {t("ledger.expenseDate")}
          <Input type="date" value={spentOn} onChange={(e) => setSpentOn(e.target.value)} className="h-8 text-xs" />
        </label>
        <label className="space-y-1 text-muted-foreground">
          {t("ledger.expenseReference")}
          <Input value={reference} onChange={(e) => setReference(e.target.value)} maxLength={200} className="h-8 text-xs" />
        </label>
        <Button type="button" size="sm" variant="outline"
          disabled={busy || !concept || !/^\d{1,8}([.,]\d{1,2})?$/.test(amount.trim()) || !spentOn || !reference.trim()}
          onClick={async () => {
            if (await record({ action: "expense", case_id: caseId, concept, amount: amount.trim(), spent_on: spentOn, reference: reference.trim() })) {
              setAmount(""); setReference("");
            }
          }}>
          {t("ledger.addExpense")}
        </Button>
      </div>
      {ledger.customer_waiting ? <p role="alert" className="text-amber-300">{t("ledger.customerWaiting")}</p> : null}
      {ledger.customer_history.map((h) => (
        <p key={h.created_at} className="text-muted-foreground">{limaDateTime(h.created_at, locale)} · {h.actor_name} · {t(`ledger.kind.${h.kind}`)}: {h.note}</p>
      ))}
      <div className="flex flex-wrap items-end gap-2">
        <label className="min-w-0 flex-1 space-y-1 text-muted-foreground">
          {t("ledger.note")}
          <Input value={note} onChange={(e) => setNote(e.target.value)} maxLength={500} className="h-8 text-xs" />
        </label>
        {!ledger.customer_waiting ? (
          <Button type="button" size="sm" variant="outline" disabled={busy || !note.trim()}
            onClick={async () => { if (await record({ action: "customer_returned", case_id: caseId, reason: note.trim() })) setNote(""); }}>
            {t("ledger.reportCustomer")}
          </Button>
        ) : area === "supervisor" ? (
          <Button type="button" size="sm" variant="outline" disabled={busy || !note.trim()}
            onClick={async () => { if (await record({ action: "customer_dismissed", case_id: caseId, reason: note.trim() })) setNote(""); }}>
            {t("ledger.dismissCustomer")}
          </Button>
        ) : null}
      </div>
    </section>
  );
}
