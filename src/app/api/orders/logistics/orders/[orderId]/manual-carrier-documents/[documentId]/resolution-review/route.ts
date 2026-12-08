import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// Read-only Supervisor view of the dispatches of one receipt: state, actor,
// dates, evidence and history. Sends nothing and changes nothing. The RPC
// refuses anyone who is not a Supervisor of the same account (42501).
export async function GET(_request: Request, { params }: {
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
    const rate = checkRateLimit(`manual-receipt-review:${auth.ctx.accountId}:${auth.ctx.userId}`, { limit: 60, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const { data, error } = await supabaseAdmin().rpc('manual_receipt_resolution_review', {
      p_account: auth.ctx.accountId, p_actor: auth.ctx.userId, p_order: orderId, p_document: documentId,
    })
    if (error) {
      if (error.code === '42501') return NextResponse.json({ error: 'not_authorized' }, { status: 403 })
      console.error('[manual-receipt] review failed:', error.code)
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    const out = (data ?? {}) as { ok?: boolean; reason?: string }
    if (out.ok !== true) return NextResponse.json({ error: out.reason ?? 'rejected' }, { status: out.reason === 'not_found' ? 404 : 409 })
    return NextResponse.json(out, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
