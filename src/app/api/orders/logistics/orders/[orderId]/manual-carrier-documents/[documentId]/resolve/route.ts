import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'
import { resolutionOutcomeResponse, validResolutionReason } from '@/lib/orders/manual-receipt-resolution'

// Supervisor-only reconciliation of an uncertain send, after checking the
// conversation/provider. The RPC enforces role, evidence and wait rules.
// This never sends messages. OFF by default.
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
    const rate = checkRateLimit(`manual-receipt-resolution:${auth.ctx.accountId}:${auth.ctx.userId}`, { limit: 10, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const body = await readJsonObject(request)
    if (!body || !isUuid(body.dispatch_id) ||
        (body.resolution !== 'confirmed_sent' && body.resolution !== 'confirmed_not_sent') ||
        body.confirmed_checked !== true || validResolutionReason(body.reason) === null ||
        (body.resolution === 'confirmed_sent' && (typeof body.wamid !== 'string' || !body.wamid.trim() || body.wamid.length > 200))) {
      return NextResponse.json({ error: 'invalid_resolution' }, { status: 400 })
    }
    // RLS-scoped preflight binds dispatch to THIS document, account, and order.
    const { data: found, error: preflightError } = await auth.ctx.supabase
      .from('order_manual_carrier_receipt_dispatches').select('id')
      .eq('account_id', auth.ctx.accountId).eq('order_id', orderId)
      .eq('document_id', documentId).eq('id', body.dispatch_id).maybeSingle()
    if (preflightError) return NextResponse.json({ error: 'resolution_unavailable' }, { status: 503 })
    if (!found) return NextResponse.json({ error: 'not_found' }, { status: 404 })
    const { data, error } = await supabaseAdmin().rpc('resolve_manual_carrier_receipt_send', {
      p_account: auth.ctx.accountId, p_actor: auth.ctx.userId, p_order: orderId,
      p_dispatch: body.dispatch_id, p_resolution: body.resolution,
      p_reason: validResolutionReason(body.reason) as string,
      p_wamid: body.resolution === 'confirmed_sent' ? (body.wamid as string).trim() : null,
    })
    if (error) {
      if (error.code === '42501') return NextResponse.json({ error: 'not_authorized' }, { status: 403 })
      console.error('[manual-receipt] resolution failed:', error.code)
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    return resolutionOutcomeResponse(data)
  } catch (error) {
    return toErrorResponse(error)
  }
}
