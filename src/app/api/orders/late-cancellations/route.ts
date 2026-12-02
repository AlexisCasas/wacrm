import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { authorizeLateCancellations, createLateRequest, listLateRequests } from '@/lib/orders/late-cancellation/service'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// GET  /api/orders/late-cancellations?q=<order reference>&limit=&cursor=
//      The requests of the caller's account. READ-ONLY, caller's client (row-level security), keyset pagination (max 50 per page).
// POST /api/orders/late-cancellations   { order_id, reason, request_key }
//      Registers a late-cancellation request and opens its AUD-12 incident (F3-03A request_late_cancellation). It does NOT cancel, approve,
//      refund, stop tracking, touch payments or message the customer. The account and the actor come from the session, never from the body.
//      Same-origin JSON only (CSRF, same-origin.ts), checked before the session is even read.
export async function GET(request: Request) {
  try {
    const auth = await authorizeLateCancellations()
    if (!auth.ok) return auth.response
    return respond(await listLateRequests(auth.ctx, auth.area, new URL(request.url).searchParams))
  } catch (error) {
    return toErrorResponse(error)
  }
}

export async function POST(request: Request) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizeLateCancellations()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`late-cancellation-request:${auth.ctx.userId}`, { limit: 30, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    return respond(await createLateRequest(auth.ctx, supabaseAdmin(), auth.visibleFrom, body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
