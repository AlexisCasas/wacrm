import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject, respond } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { withdrawManualCarrierDocument } from '@/lib/orders/manual-carrier-corrections'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// OLVA-FIX-02. OFF by default. Withdraws a manual carrier receipt (never deletes it).
// Account, user and role come from the session; the database repeats every check.
export async function POST(request: Request, { params }: {
  params: Promise<{ orderId: string; documentId: string }>
}) {
  try {
    if (process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED !== 'true') {
      return NextResponse.json({ error: 'manual_receipt_withdraw_not_enabled' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId, documentId } = await params
    if (!isUuid(orderId) || !isUuid(documentId)) return NextResponse.json({ error: 'invalid_id' }, { status: 400 })
    const limit = checkRateLimit(`manual-receipt-withdraw:${auth.ctx.accountId}:${auth.ctx.userId}`,
      { limit: 10, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_request' }, { status: 400 })
    return respond(await withdrawManualCarrierDocument(auth.ctx, supabaseAdmin(), {
      orderId, documentId, requestKey: body.request_key, reason: body.reason,
      acknowledgeSent: body.acknowledge_sent === true,
    }))
  } catch (error) {
    return toErrorResponse(error)
  }
}
