import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'
import { resolutionOutcomeResponse, validResolutionReason } from '@/lib/orders/manual-receipt-resolution'

// Marks a stale 'sending' receipt as 'uncertain' FOR MANUAL REVIEW ONLY.
// Never claims delivery, changes payment state, or resends the document.
// Supervisor-only (enforced by the RPC). Disabled by default.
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
    if (!isUuid(orderId) || !isUuid(documentId)) {
      return NextResponse.json({ error: 'invalid_id' }, { status: 400 })
    }
    const rate = checkRateLimit(
      `manual-receipt-interrupted:${auth.ctx.accountId}:${auth.ctx.userId}`,
      { limit: 10, windowMs: 60_000 },
    )
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const body = await readJsonObject(request)
    if (!body || !isUuid(body.dispatch_id) ||
        validResolutionReason(body.reason) === null) {
      return NextResponse.json({ error: 'invalid_request' }, { status: 400 })
    }
    const { data: dispatch, error: lookupError } = await auth.ctx.supabase
      .from('order_manual_carrier_receipt_dispatches')
      .select('id')
      .eq('account_id', auth.ctx.accountId)
      .eq('order_id', orderId)
      .eq('document_id', documentId)
      .eq('id', body.dispatch_id)
      .maybeSingle()
    if (lookupError) return NextResponse.json({ error: 'dispatch_unavailable' }, { status: 503 })
    if (!dispatch) return NextResponse.json({ error: 'not_found' }, { status: 404 })
    const { data, error } = await supabaseAdmin().rpc('flag_stale_manual_receipt_for_review', {
      p_account: auth.ctx.accountId,
      p_actor: auth.ctx.userId,
      p_order: orderId,
      p_dispatch: body.dispatch_id,
      p_reason: validResolutionReason(body.reason) as string,
    })
    if (error) {
      if (error.code === '42501') return NextResponse.json({ error: 'not_authorized' }, { status: 403 })
      console.error('[manual-receipt] flag interrupted failed:', error.code)
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    return resolutionOutcomeResponse(data)
  } catch (error) {
    return toErrorResponse(error)
  }
}
