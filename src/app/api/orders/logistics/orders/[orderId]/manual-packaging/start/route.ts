import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// No UI uses this endpoint. Explicitly OFF by default until complete local
// QA of receipt upload, manual dispatch ledger and Shalom regression.
export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    if (process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_PACKAGING_ENABLED !== 'true') {
      return NextResponse.json({ error: 'manual_packaging_not_enabled' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })

    const rate = checkRateLimit(`manual-packaging:${auth.ctx.accountId}:${auth.ctx.userId}`, { limit: 20, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const body = await readJsonObject(request)
    const receiptDocumentId = body?.receipt_document_id
    if (!isUuid(receiptDocumentId)) return NextResponse.json({ error: 'invalid_receipt_document_id' }, { status: 400 })

    // Session-derived account and actor; the RPC verifies both and the order again.
    const { data, error } = await supabaseAdmin().rpc('start_manual_carrier_packaging', {
      p_account: auth.ctx.accountId,
      p_actor: auth.ctx.userId,
      p_order: orderId,
      p_receipt_document: receiptDocumentId,
    })
    if (error) {
      if (error.code === '42501') return NextResponse.json({ error: 'not_found' }, { status: 404 })
      // FIX-02: a withdrawn receipt is refused by the database guard; answer with a clear 409 instead of a 500.
      if (error.code === '23514') return NextResponse.json({ error: 'receipt_withdrawn' }, { status: 409 })
      console.error('[manual-packaging] start failed:', error.code)
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    let outcome = (data ?? {}) as { ok?: boolean; status?: string; changed?: boolean; reason?: string }
    // FIX-02: after "Reiniciar embalaje" the same row waits as 'restarted'; the existing function answers
    // "already started" for it, so a NEW cycle is opened by the reopen RPC (which refuses any other state).
    if ((outcome.ok === false && outcome.reason === 'packaging_already_started') || (outcome.ok === true && outcome.status === 'restarted')) {
      const reopened = await supabaseAdmin().rpc('reopen_manual_carrier_packaging', {
        p_account: auth.ctx.accountId, p_actor: auth.ctx.userId, p_order: orderId, p_receipt_document: receiptDocumentId,
      })
      if (reopened.error) {
        if (reopened.error.code === '42501') return NextResponse.json({ error: 'not_found' }, { status: 404 })
        if (reopened.error.code === '23514') return NextResponse.json({ error: 'receipt_withdrawn' }, { status: 409 })
        console.error('[manual-packaging] reopen failed:', reopened.error.code)
        return NextResponse.json({ error: 'internal_error' }, { status: 500 })
      }
      const again = (reopened.data ?? {}) as typeof outcome
      if (again.ok === true || again.reason !== 'not_restarted') outcome = again
    }
    if (outcome.ok !== true) return NextResponse.json({ error: outcome.reason ?? 'rejected' }, { status: 409 })
    return NextResponse.json({ status: outcome.status, changed: outcome.changed === true },
      { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
