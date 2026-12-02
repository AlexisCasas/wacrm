import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// Only cancels a stale claim that has NOT reached 'sending'.
// No automatic resend; this endpoint is OFF by default and has no UI consumer.
export async function POST(request: Request, { params }: {
  params: Promise<{ orderId: string; documentId: string }>
}) {
  try {
    if (process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED !== 'true') {
      return NextResponse.json({ error: 'manual_receipt_resolution_not_enabled' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId, documentId } = await params
    if (!isUuid(orderId) || !isUuid(documentId)) return NextResponse.json({ error: 'invalid_id' }, { status: 400 })
    const limit = checkRateLimit(`manual-claim-cancel:${auth.ctx.accountId}:${auth.ctx.userId}`,
      { limit: 10, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const input = await readJsonObject(request)
    if (!input || !isUuid(input.dispatch_id) || typeof input.reason !== 'string' ||
        !input.reason.trim() || input.reason.trim().length > 500 ||
        /[\u0000-\u001f\u007f-\u009f]/u.test(input.reason)) {
      return NextResponse.json({ error: 'invalid_request' }, { status: 400 })
    }
    const { data: dispatch, error: lookupError } = await auth.ctx.supabase
      .from('order_manual_carrier_receipt_dispatches').select('id')
      .eq('account_id', auth.ctx.accountId).eq('order_id', orderId)
      .eq('document_id', documentId).eq('id', input.dispatch_id).maybeSingle()
    if (lookupError) return NextResponse.json({ error: 'dispatch_unavailable' }, { status: 503 })
    if (!dispatch) return NextResponse.json({ error: 'not_found' }, { status: 404 })
    const { data, error } = await supabaseAdmin().rpc('cancel_abandoned_manual_receipt_claim', {
      p_account: auth.ctx.accountId, p_actor: auth.ctx.userId, p_order: orderId,
      p_dispatch: input.dispatch_id, p_reason: input.reason.trim(),
    })
    if (error) {
      if (error.code === '42501') return NextResponse.json({ error: 'not_authorized' }, { status: 403 })
      console.error('[manual-receipt] cancel abandoned failed:', error.code)
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    const out = (data ?? {}) as { ok?: boolean; changed?: boolean; status?: string; reason?: string }
    if (out.ok !== true) return NextResponse.json({ error: out.reason ?? 'rejected' }, { status: 409 })
    return NextResponse.json({ status: out.status, changed: out.changed === true },
      { headers: { 'Cache-Control': 'no-store' } })
  } catch(error) {
    return toErrorResponse(error)
  }
}
