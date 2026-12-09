"use client";

// F3-03B: the evaluation of one request: current facts, observations, and the approve / reject RECORD when the account allows it.
// Nothing on this section cancels an order or moves money; the text says so next to the buttons.
import { useCallback, useEffect, useState } from "react";
import { Button } from "@/components/ui/button";
import { LateCancellationExecutionSection } from "./late-cancellation-execution-section";
import type { LateDecision, LateDecisionView, ReviewNoteKind } from "@/lib/orders/late-cancellation/decision-types";

const KINDS: ReviewNoteKind[] = ["observation", "financial_followup", "physical_followup", "needs_clarification"];

const COPY = {
  es: {
    facts: "Situación actual", paid: "Cobrado confirmado", unconfirmed: "Pagos sin confirmar", advance: "Decisión sobre el adelanto",
    refunded: "Devuelto (registrado)", documents: "Documentos", messages: "Mensajes enviados", none: "Sin decidir",
    advanceValues: { yes: "Devolver", no: "No devolver", pending: "Pendiente" },
    notes: "Observaciones", noNotes: "Sin observaciones.", kind: "Tipo", note: "Observación", addNote: "Agregar observación",
    kinds: { observation: "General", financial_followup: "Seguimiento de dinero", physical_followup: "Seguimiento físico", needs_clarification: "Falta aclarar" },
    decisions: "Decisiones", noDecisions: "Sin decisión registrada.", reason: "Motivo", evidence: "Evidencia o sustento",
    approve: "Registrar aprobación", reject: "Registrar rechazo", approved: "Aprobada", rejected: "Rechazada",
    effect: "Es un registro: no anula el pedido, no detiene la guía, no devuelve ni retiene dinero y no avisa al cliente.",
    blocked: {
      decisions_disabled: "Las decisiones están desactivadas: falta definir quién puede aprobar.",
      approver_required: "Su usuario no está autorizado para aprobar o rechazar.",
      case_closed: "El caso ya está cerrado.",
    },
    errors: {
      stale_version: "Alguien registró otra decisión. Revise y vuelva a intentar.", order_cancelled: "El pedido ya está anulado.",
      order_closed: "El pedido ya fue entregado o finalizado.", advance_decision_required: "Registre primero la decisión sobre el adelanto en «Adelantos».",
      advance_module_required: "Hay dinero en este pedido y el módulo de adelantos está desactivado.", case_closed: "El caso ya está cerrado.",
      other: "No se pudo guardar.",
    },
    failed: "No se pudo cargar la evaluación.",
  },
  en: {
    facts: "Current situation", paid: "Confirmed payments", unconfirmed: "Unconfirmed payments", advance: "Advance decision",
    refunded: "Refunded (recorded)", documents: "Documents", messages: "Messages sent", none: "Not decided",
    advanceValues: { yes: "Return it", no: "Do not return it", pending: "Pending" },
    notes: "Observations", noNotes: "No observations.", kind: "Kind", note: "Observation", addNote: "Add observation",
    kinds: { observation: "General", financial_followup: "Money follow-up", physical_followup: "Physical follow-up", needs_clarification: "Needs clarification" },
    decisions: "Decisions", noDecisions: "No decision recorded.", reason: "Reason", evidence: "Evidence or support",
    approve: "Record approval", reject: "Record rejection", approved: "Approved", rejected: "Rejected",
    effect: "This is a record: it does not cancel the order, stop the guide, return or keep money, or notify the customer.",
    blocked: {
      decisions_disabled: "Decisions are off: who may approve has not been defined.",
      approver_required: "Your user is not allowed to approve or reject.",
      case_closed: "The case is already closed.",
    },
    errors: {
      stale_version: "Someone recorded another decision. Review it and try again.", order_cancelled: "The order is already cancelled.",
      order_closed: "The order was already delivered or finalized.", advance_decision_required: "Record the advance decision under “Advances” first.",
      advance_module_required: "This order has money and the advances module is off.", case_closed: "The case is already closed.",
      other: "Could not save.",
    },
    failed: "Could not load the evaluation.",
  },
};

const key = () => crypto.randomUUID();
const money = (value: number) => `S/ ${value.toFixed(2)}`;
const when = (value: string, locale: string) => new Date(value).toLocaleString(locale, { timeZone: "America/Lima" });

export function LateCancellationDecisionSection({ requestId, locale, onDecisionsEnabled }: {
  requestId: string; locale: string; onDecisionsEnabled: (enabled: boolean) => void;
}) {
  const t = locale.startsWith("es") ? COPY.es : COPY.en;
  const [view, setView] = useState<LateDecisionView | null>(null);
  const [failed, setFailed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [kind, setKind] = useState<ReviewNoteKind>("observation");
  const [note, setNote] = useState("");
  const [reason, setReason] = useState("");
  const [evidence, setEvidence] = useState("");
  const [reload, setReload] = useState(0);
  const base = `/api/orders/late-cancellations/${encodeURIComponent(requestId)}`;
  const refresh = useCallback(() => setReload((n) => n + 1), []);

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        const res = await fetch(`${base}/decision`, { cache: "no-store" });
        if (!res.ok) throw new Error("unavailable");
        const body = (await res.json()) as LateDecisionView;
        if (!cancelled) {
          setView(body);
          setFailed(false);
          onDecisionsEnabled(body.blocked !== "decisions_disabled");
        }
      } catch {
        if (!cancelled) setFailed(true);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [base, reload, onDecisionsEnabled]);

  const post = async (path: "notes" | "decision", body: Record<string, unknown>) => {
    setBusy(true);
    setError(null);
    try {
      const res = await fetch(`${base}/${path}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
      if (res.ok) return true;
      const answer = (await res.json().catch(() => ({}))) as { error?: string };
      setError((t.errors as Record<string, string>)[answer.error ?? ""] ?? t.errors.other);
      return false;
    } catch {
      setError(t.errors.other);
      return false;
    } finally {
      setBusy(false);
      refresh();
    }
  };

  if (failed) return <p role="alert" className="text-sm">{t.failed}</p>;
  if (!view) return null;
  const { facts } = view;
  const decide = async (decision: LateDecision) => {
    const saved = await post("decision", {
      decision, reason: reason.trim(), evidence: evidence.trim(), expected_version: view.decisions[0]?.version ?? 0, request_key: key(),
    });
    if (saved) {
      setReason("");
      setEvidence("");
    }
  };
  const rows: Array<[string, string]> = [
    [t.paid, money(facts.paid_confirmed)],
    [t.unconfirmed, String(facts.payments_unconfirmed)],
    [t.advance, facts.advance_decision
      ? `${t.advanceValues[facts.advance_decision]}${facts.advance_planned_amount === null ? "" : ` · ${money(facts.advance_planned_amount)}`}`
      : t.none],
    [t.refunded, money(facts.refunded)],
    [t.documents, String(facts.documents)],
    [t.messages, String(facts.messages_sent)],
  ];

  return (
    <div className="space-y-4 border-t border-border pt-3 text-sm">
      <section aria-label={t.facts}>
        <h4 className="font-medium">{t.facts}</h4>
        <dl className="grid gap-2 sm:grid-cols-3">
          {rows.map(([label, value]) => (
            <div key={label}><dt className="text-muted-foreground">{label}</dt><dd>{value}</dd></div>
          ))}
        </dl>
      </section>

      <section aria-label={t.notes} className="space-y-2">
        <h4 className="font-medium">{t.notes}</h4>
        {view.notes.length === 0 && <p className="text-muted-foreground">{t.noNotes}</p>}
        <ul className="space-y-1">
          {view.notes.map((n) => (
            <li key={n.id}>{when(n.created_at, locale)} · {n.actor_name} · {t.kinds[n.note_kind]}: {n.note}</li>
          ))}
        </ul>
        <div className="flex flex-wrap items-end gap-2">
          <label className="block">{t.kind}
            <select className="mt-1 block h-9 rounded-lg border border-border bg-background px-2" value={kind} onChange={(e) => setKind(e.target.value as ReviewNoteKind)}>
              {KINDS.map((k) => <option key={k} value={k}>{t.kinds[k]}</option>)}
            </select>
          </label>
          <label className="block min-w-0 flex-1">{t.note}
            <input className="mt-1 block h-9 w-full rounded-lg border border-border bg-background px-2" value={note} maxLength={500} onChange={(e) => setNote(e.target.value)} />
          </label>
          <Button type="button" size="sm" variant="outline" disabled={busy || !note.trim()}
            onClick={async () => { if (await post("notes", { note_kind: kind, note: note.trim(), request_key: key() })) setNote(""); }}>
            {t.addNote}
          </Button>
        </div>
      </section>

      <section aria-label={t.decisions} className="space-y-2">
        <h4 className="font-medium">{t.decisions}</h4>
        {view.decisions.length === 0 && <p className="text-muted-foreground">{t.noDecisions}</p>}
        <ul className="space-y-1">
          {view.decisions.map((d) => (
            <li key={d.version}>{when(d.created_at, locale)} · {d.actor_name} · {t[d.decision]}: {d.reason} — {d.evidence}</li>
          ))}
        </ul>
        {view.blocked ? (
          <p className="text-muted-foreground">{t.blocked[view.blocked]}</p>
        ) : (
          <div className="space-y-2">
            <label className="block">{t.reason}
              <input className="mt-1 block h-9 w-full rounded-lg border border-border bg-background px-2" value={reason} maxLength={500} onChange={(e) => setReason(e.target.value)} />
            </label>
            <label className="block">{t.evidence}
              <textarea className="mt-1 block w-full rounded-lg border border-border bg-background px-2 py-1" value={evidence} maxLength={1000} onChange={(e) => setEvidence(e.target.value)} />
            </label>
            <p className="text-muted-foreground">{t.effect}</p>
            <div className="flex flex-wrap gap-2">
              <Button type="button" size="sm" disabled={busy || !reason.trim() || !evidence.trim()} onClick={() => decide("approved")}>{t.approve}</Button>
              <Button type="button" size="sm" variant="outline" disabled={busy || !reason.trim() || !evidence.trim()} onClick={() => decide("rejected")}>{t.reject}</Button>
            </div>
          </div>
        )}
      </section>
      {(view.decisions[0]?.decision === "approved" || facts.cancelled) && (
        <LateCancellationExecutionSection requestId={requestId} locale={locale} decisionVersion={view.decisions[0]?.version ?? 0} />
      )}
      {error && <p role="alert" className="text-destructive">{error}</p>}
    </div>
  );
}
