import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorizeAdvance } from '@/lib/orders/advances/http'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { readJsonObject, respondPayment } from '@/lib/orders/payments/http'
import { readRefundProof, voidCancellationRefund } from '@/lib/orders/payments/refunds'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

type Params = { params: Promise<{ orderId: string; refundId: string }> }

// GET: short-lived link to the proof. POST { reason }: SUPERVISOR voids a wrong record (nothing is edited or deleted).
export async function GET(_request: Request, { params }: Params) {
  try {
    const auth = await authorizeAdvance()
    if (!auth.ok) return auth.response
    const { orderId, refundId } = await params
    return respondPayment(await readRefundProof(auth.ctx, supabaseAdmin(), orderId, refundId))
  } catch (error) {
    return toErrorResponse(error)
  }
}

export async function POST(request: Request, { params }: Params) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizeAdvance()
    if (!auth.ok) return auth.response
    if (auth.area !== 'supervisor') return NextResponse.json({ error: 'supervisor_required' }, { status: 403 })
    const limit = checkRateLimit(`payments-actions:${auth.ctx.userId}`, { limit: 60, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { orderId, refundId } = await params
    return respondPayment(await voidCancellationRefund(auth.ctx, supabaseAdmin(), orderId, refundId, body.reason))
  } catch (error) {
    return toErrorResponse(error)
  }
}
