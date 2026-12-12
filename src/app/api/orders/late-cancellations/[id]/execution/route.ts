import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { executeLateCancellation, getExecutionView } from '@/lib/orders/late-cancellation/execution-service'
import { authorizeLateCancellations } from '@/lib/orders/late-cancellation/service'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// F3-03B. GET: whether the approved cancellation can be executed. POST: execute it (off unless the operator switched it on for the account).
type Params = { params: Promise<{ id: string }> }

export async function GET(_request: Request, { params }: Params) {
  try {
    const auth = await authorizeLateCancellations()
    if (!auth.ok) return auth.response
    const { id } = await params
    return respond(await getExecutionView(auth.ctx, supabaseAdmin(), id))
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
    const limit = checkRateLimit(`late-cancel-execute:${auth.ctx.userId}`, { limit: 10, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { id } = await params
    return respond(await executeLateCancellation(auth.ctx, supabaseAdmin(), id, body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
