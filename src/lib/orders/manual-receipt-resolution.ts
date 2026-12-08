import { NextResponse } from 'next/server'
import { RESOLUTION_REASON_MAX, RESOLUTION_REASON_MIN, validResolutionReason } from '@/lib/orders/manual-receipt-resolution-rules'

// Shared helpers of the Supervisor-only resolution routes of uncertain
// manual-carrier receipt sends. Pure; nothing here sends a message.

export { RESOLUTION_REASON_MIN, RESOLUTION_REASON_MAX, validResolutionReason }

interface RpcOutcome {
  ok?: boolean
  changed?: boolean
  status?: string
  reason?: string
  detail?: string
  wait_seconds?: number
  evidence_level?: string
}

/** Maps the jsonb outcome of the resolution RPCs to an HTTP response. */
export function resolutionOutcomeResponse(data: unknown): NextResponse {
  const out = (data ?? {}) as RpcOutcome
  if (out.ok !== true) {
    const reason = out.reason ?? 'rejected'
    const status = reason === 'reason_required' || reason === 'wamid_required' || reason === 'invalid_resolution' ? 400 : 409
    return NextResponse.json({
      error: reason,
      ...(out.detail ? { detail: out.detail } : {}),
      ...(typeof out.wait_seconds === 'number' ? { wait_seconds: out.wait_seconds } : {}),
    }, { status })
  }
  return NextResponse.json({
    changed: out.changed === true,
    status: out.status,
    ...(out.evidence_level ? { evidence_level: out.evidence_level } : {}),
  }, { headers: { 'Cache-Control': 'no-store' } })
}
