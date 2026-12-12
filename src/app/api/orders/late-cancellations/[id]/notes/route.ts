import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { recordLateNote } from '@/lib/orders/late-cancellation/decision-service'
import { authorizeLateCancellations } from '@/lib/orders/late-cancellation/service'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// F3-03B. POST: add an evaluation observation to a late-cancellation request (append only; it decides nothing).
export async function POST(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizeLateCancellations()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`late-cancel-note:${auth.ctx.userId}`, { limit: 20, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { id } = await params
    return respond(await recordLateNote(auth.ctx, supabaseAdmin(), id, body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
