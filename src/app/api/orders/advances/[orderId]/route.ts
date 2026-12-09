import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorizeAdvance } from '@/lib/orders/advances/http'
import { readAdvance, recordAdvanceDecision } from '@/lib/orders/advances/service'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { readJsonObject, respondPayment } from '@/lib/orders/payments/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// D03: the decision about the advance of one order. GET: current state and history. POST: record or correct it
// { request_key, expected_version, decision: yes|no|pending, planned_amount?, reason, support? }. No money is moved.
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorizeAdvance()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    return respondPayment(await readAdvance(auth.ctx, supabaseAdmin(), orderId))
  } catch (error) {
    return toErrorResponse(error)
  }
}

export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizeAdvance()
    if (!auth.ok) return auth.response
    const rate = checkRateLimit(`advance-decision:${auth.ctx.userId}`, { limit: 30, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_request' }, { status: 400 })
    const { orderId } = await params
    return respondPayment(await recordAdvanceDecision(auth.ctx, supabaseAdmin(), orderId, body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
