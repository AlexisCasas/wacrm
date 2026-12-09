"use client";

// F3-03B / F3-04B: shown once a cancellation was approved or the order is already cancelled. Executing is IRREVERSIBLE and stays off until an
// operator switches it on; the screen can never do that. Neither button refunds, keeps money or writes to the customer.
import { useCallback, useEffect, useState } from "react";

import { Button } from "@/components/ui/button";
import type { ExecutionView } from "@/lib/orders/late-cancellation/execution-service";

const COPY = {
  es: {
    title: "Ejecución y retorno", reason: "Motivo", execute: "Anular el pedido", confirm: "Confirmo que la anulación es irreversible",
    effect: "Anula el pedido y detiene el seguimiento. Conserva vouchers, pagos, guía y mensajes. No devuelve dinero ni avisa al cliente.",
    executed: "Anulación ejecutada", cancelled: "El pedido está anulado.", openReturn: "Registrar retorno del paquete",
    returned: "Retorno registrado: continúa en «Seguimiento de no recogidos».", failed: "No se pudo completar.",
    blockers: {
      execution_disabled: "La ejecución está desactivada: falta definir quién puede anular.", no_approval: "No hay una aprobación vigente.",
      order_closed: "El pedido ya fue entregado o finalizado.", case_closed: "El caso ya está cerrado.",
      unconfirmed_payments: "Hay pagos sin confirmar: concílialos primero.", advance_decision_required: "Falta la decisión sobre el adelanto.",
      facts_changed: "El pedido cambió desde la aprobación: hay que revisarla.", order_cancelled: "El pedido ya está anulado.",
    },
    errors: {
      approver_required: "Su usuario no está autorizado.", supervisor_required: "Con pagos confirmados solo puede anular un Supervisor.",
      paid_requires_ack: "Hay pagos confirmados: marque la confirmación.", stale_version: "La decisión cambió. Revise de nuevo.",
      nothing_to_return: "El paquete no salió del almacén: no hay retorno.", returns_disabled: "El seguimiento de retornos está desactivado.",
      not_a_late_cancellation: "El pedido no está anulado todavía.",
    },
  },
  en: {
    title: "Execution and return", reason: "Reason", execute: "Cancel the order", confirm: "I confirm the cancellation cannot be undone",
    effect: "Cancels the order and stops tracking. Keeps vouchers, payments, guide and messages. Returns no money and notifies nobody.",
    executed: "Cancellation executed", cancelled: "The order is cancelled.", openReturn: "Record the parcel's return",
    returned: "Return recorded: it continues in the non-pickup tray.", failed: "Could not complete.",
    blockers: {
      execution_disabled: "Execution is off: who may cancel has not been defined.", no_approval: "There is no current approval.",
      order_closed: "The order was already delivered or finalized.", case_closed: "The case is already closed.",
      unconfirmed_payments: "There are unconfirmed payments: reconcile them first.", advance_decision_required: "The advance decision is missing.",
      facts_changed: "The order changed since the approval: review it again.", order_cancelled: "The order is already cancelled.",
    },
    errors: {
      approver_required: "Your user is not allowed.", supervisor_required: "With confirmed payments only a Supervisor may cancel.",
      paid_requires_ack: "There are confirmed payments: tick the confirmation.", stale_version: "The decision changed. Review it again.",
      nothing_to_return: "The parcel never left the warehouse: nothing to return.", returns_disabled: "Return tracking is off.",
      not_a_late_cancellation: "The order is not cancelled yet.",
    },
  },
};

export function LateCancellationExecutionSection({ requestId, locale, decisionVersion }: { requestId: string; locale: string; decisionVersion: number }) {
  const t = locale.startsWith("es") ? COPY.es : COPY.en;
  const [view, setView] = useState<ExecutionView | null>(null);
  const [reason, setReason] = useState("");
  const [ack, setAck] = useState(false);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [reload, setReload] = useState(0);
  // one key per intention: a retry after a lost answer is the same execution
  const [requestKey, setRequestKey] = useState(() => crypto.randomUUID());
  const base = `/api/orders/late-cancellations/${encodeURIComponent(requestId)}`;
  const refresh = useCallback(() => setReload((n) => n + 1), []);

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        const res = await fetch(`${base}/execution`, { cache: "no-store" });
        const body = res.ok ? ((await res.json()) as ExecutionView) : null;
        if (!cancelled && body && Array.isArray(body.blockers)) setView(body);
      } catch {
        // the section stays hidden; nothing can be executed without the server's answer
      }
    })();
    return () => { cancelled = true; };
  }, [base, reload, decisionVersion]);

  const post = async (path: "execution" | "return", body: Record<string, unknown>, done: string) => {
    setBusy(true);
    setMessage(null);
    try {
      const res = await fetch(`${base}/${path}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
      if (res.ok) {
        setMessage(done);
        setReason("");
        setRequestKey(crypto.randomUUID());
      } else {
        const answer = (await res.json().catch(() => ({}))) as { error?: string };
        const known = { ...t.blockers, ...t.errors } as Record<string, string>;
        setMessage(known[answer.error ?? ""] ?? t.failed);
      }
    } catch {
      setMessage(t.failed);
    } finally {
      setBusy(false);
      refresh();
    }
  };

  if (!view) return null;
  const blockers = view.blockers.filter((b) => !(view.cancelled && b === "order_cancelled"));
  return (
    <section aria-label={t.title} className="space-y-2 border-t border-border pt-3 text-sm">
      <h4 className="font-medium">{t.title}</h4>
      {view.executed && <p>{t.executed}: {view.executed.actor_name} · {view.executed.reason}</p>}
      {view.cancelled && !view.executed && <p>{t.cancelled}</p>}
      {!view.cancelled && blockers.length > 0 && (
        <ul className="list-disc pl-5 text-muted-foreground">
          {blockers.map((b) => <li key={b}>{(t.blockers as Record<string, string>)[b] ?? t.failed}</li>)}
        </ul>
      )}
      {(view.cancelled || blockers.length === 0) && (
        <label className="block">{t.reason}
          <input className="mt-1 block h-9 w-full rounded-lg border border-border bg-background px-2" value={reason} maxLength={300} onChange={(e) => setReason(e.target.value)} />
        </label>
      )}
      {!view.cancelled && blockers.length === 0 && (
        <>
          <p className="text-muted-foreground">{t.effect}</p>
          <label className="flex items-center gap-2"><input type="checkbox" checked={ack} onChange={(e) => setAck(e.target.checked)} />{t.confirm}</label>
          <Button type="button" size="sm" variant="destructive" disabled={busy || !ack || !reason.trim()}
            onClick={() => void post("execution", { reason: reason.trim(), expected_version: decisionVersion, request_key: requestKey, acknowledge_paid: ack }, t.executed)}>
            {t.execute}
          </Button>
        </>
      )}
      {view.cancelled && (
        <Button type="button" size="sm" variant="outline" disabled={busy || !reason.trim()} onClick={() => void post("return", { reason: reason.trim() }, t.returned)}>
          {t.openReturn}
        </Button>
      )}
      {message && <p role="status">{message}</p>}
    </section>
  );
}
