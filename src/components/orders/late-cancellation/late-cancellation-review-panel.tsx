"use client";

// F3-03B: read-only preview of the requested cancellation review.
// No approve/reject/refund or stock operations and no privileged data access.
import { useEffect, useState } from "react";
import { Button } from "@/components/ui/button";
import type { LateReviewPreview } from "@/lib/orders/late-cancellation/review-preview-service";
import { LateCancellationDecisionSection } from "./late-cancellation-decision-section";

type Gate = LateReviewPreview["review"]["gates"][number];
const COPY: Record<string, { title: string; note: string; loading: string; failed: string; retry: string; close: string;
  atRequest: string; current: string; unknown: string; historical: string; approved: string; gates: Record<Gate,string> }> = {
  es: {
    title: "Revisión preliminar", note: "Solo información. No autoriza cancelación, reembolso ni disponibilidad de inventario.",
    loading: "Consultando estado actual…", failed: "No se pudo consultar la revisión.", retry: "Reintentar", close: "Cerrar",
    atRequest: "Al solicitar", current: "Estado actual", unknown: "Por verificar",
    historical: "Los datos de pago de la solicitud son históricos; no están conciliados.",
    approved: "Pendiente de autorización y validación", gates: {
      business_policy_pending: "Falta política comercial aprobada",
      authorizer_policy_pending: "Falta definición del aprobador",
      financial_reconciliation_required: "Requiere conciliación financiera",
      physical_status_verification_required: "Requiere verificación física",
      source_discrepancy_review_required: "Revisar cambios o inconsistencias de estado",
    },
  },
  en: {
    title: "Preliminary review", note: "Information only. Does not approve cancellation, refund or inventory release.",
    loading: "Checking current state…", failed: "Unable to load review.", retry: "Retry", close: "Close",
    atRequest: "At request", current: "Current status", unknown: "Needs verification",
    historical: "Payment flags from the request are historical and not reconciled.",
    approved: "Pending authorization and verification", gates: {
      business_policy_pending: "Approved business policy is missing",
      authorizer_policy_pending: "Approver policy is missing",
      financial_reconciliation_required: "Financial reconciliation is required",
      physical_status_verification_required: "Physical verification is required",
      source_discrepancy_review_required: "Review state changes or discrepancies",
    },
  },
  ko: {
    title: "예비 검토", note: "정보 조회 전용. 취소, 환불 또는 재고 해제를 승인하지 않습니다.",
    loading: "현재 상태 확인 중…", failed: "검토 내용을 불러올 수 없습니다.", retry: "다시 시도", close: "닫기",
    atRequest: "요청 당시", current: "현재 상태", unknown: "확인 필요",
    historical: "요청 당시의 결제 정보는 과거 기록이며 정산되지 않았습니다.",
    approved: "승인 및 확인 대기 중", gates: {
      business_policy_pending: "승인된 업무 정책 필요",
      authorizer_policy_pending: "승인 담당자 정책 필요",
      financial_reconciliation_required: "재무 대사 필요",
      physical_status_verification_required: "실물 확인 필요",
      source_discrepancy_review_required: "상태 변경 또는 불일치 확인 필요",
    },
  },
};
export function LateCancellationReviewPanel({ requestId, onClose, locale }: {
  requestId: string; onClose: () => void; locale: string;
}) {
  const t = COPY[locale.split("-")[0]] ?? COPY.en;
  const [retry, setRetry] = useState(0);
  const [data, setData] = useState<LateReviewPreview | null>(null);
  const [error, setError] = useState(false);
  const [loading, setLoading] = useState(true);
  // Once the account has switched decisions on, "no approver policy" is no longer true.
  const [decisionsOn, setDecisionsOn] = useState(false);
  useEffect(() => {
    const controller = new AbortController();
    setData(null); setError(false); setLoading(true);
    void (async () => {
      try {
        const res = await fetch(`/api/orders/late-cancellations/${encodeURIComponent(requestId)}/review`, {
          cache: "no-store", signal: controller.signal,
        });
        if (!res.ok) throw new Error("review_not_available");
        const body = (await res.json()) as LateReviewPreview;
        if (body.request_id !== requestId || body.review?.can_approve !== false ||
            body.review?.can_refund !== false || body.review?.can_release_stock !== false ||
            !Array.isArray(body.review.gates)) throw new Error("invalid_review");
        if (!controller.signal.aborted) setData(body);
      } catch {
        if (!controller.signal.aborted) setError(true);
      } finally {
        if (!controller.signal.aborted) setLoading(false);
      }
    })();
    return () => controller.abort();
  }, [requestId, retry]);
  return (
    <section aria-label={t.title} className="space-y-3 rounded-xl border border-border p-4">
      <div className="flex items-center justify-between gap-3">
        <h3 className="font-semibold">{t.title}</h3>
        <Button type="button" variant="ghost" size="sm" onClick={onClose}>{t.close}</Button>
      </div>
      <p className="text-sm text-muted-foreground">{t.note}</p>
      {loading && <p role="status" className="text-sm">{t.loading}</p>}
      {error && <div className="flex items-center gap-2"><p role="alert" className="text-sm">{t.failed}</p>
        <Button size="sm" type="button" variant="outline" onClick={() => setRetry(value => value + 1)}>{t.retry}</Button></div>}
      {data && !loading && !error && (
        <div className="space-y-3 text-sm">
          <p className="font-medium">{t.approved}</p>
          <dl className="grid gap-2 sm:grid-cols-2">
            <div><dt className="text-muted-foreground">{t.atRequest}</dt><dd>{data.situation_at_request}</dd></div>
            <div><dt className="text-muted-foreground">{t.current}</dt><dd>{data.current_situation ?? t.unknown}</dd></div>
          </dl>
          <p className="text-muted-foreground">{t.historical}</p>
          <ul className="list-disc space-y-1 pl-5">
            {data.review.gates.filter(gate => !decisionsOn || (gate !== "business_policy_pending" && gate !== "authorizer_policy_pending")).map(gate => <li key={gate}>{t.gates[gate] ?? t.unknown}</li>)}
          </ul>
        </div>
      )}
      <LateCancellationDecisionSection key={requestId} requestId={requestId} locale={locale} onDecisionsEnabled={setDecisionsOn} />
    </section>
  );
}
