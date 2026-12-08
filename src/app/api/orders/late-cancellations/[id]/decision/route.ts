import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { getLateDecisionView, recordLateDecision } from '@/lib/orders/late-cancellation/decision-service'
import { authorizeLateCancellations } from '@/lib/orders/late-cancellation/service'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// F3-03B. GET: current facts, history and whether this person may decide. POST: RECORD an approval or rejection (nothing is executed).
// Recording is off unless the account switched decisions on AND named this person as approver; the database checks both.
type Params = { params: Promise<{ id: string }> }

export async function GET(_request: Request, { params }: Params) {
  try {
    const auth = await authorizeLateCancellations()
    if (!auth.ok) return auth.response
    const { id } = await params
    return respond(await getLateDecisionView(auth.ctx, supabaseAdmin(), id))
  } catch (error) {
    return toErrorResponse(error)
  }
}

export async function POST(request: Request, { params }: Params) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizeLateCancellations()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`late-cancel-decision:${auth.ctx.userId}`, { limit: 20, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { id } = await params
    return respond(await recordLateDecision(auth.ctx, supabaseAdmin(), id, body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
