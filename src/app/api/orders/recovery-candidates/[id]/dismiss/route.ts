import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { authorizeRecovery, dismissCandidate } from '@/lib/orders/recovery-candidates/service'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// POST /api/orders/recovery-candidates/[id]/dismiss   { reason }
// The only write of the inbox: dismiss_recovery_candidate (F3-04A). It says nothing about the order: it does not cancel, reserve, resell, refund or message.
// Allowed only to logistics and supervisor AND only while RECOVERY_CANDIDATES_DISMISS_ENABLED is 'true' (off by default); any other case is 403
// dismiss_not_authorized before anything is read (service.ts). It is not the D05 decision about authorising cancellations or resales.
// Same-origin JSON only (CSRF), checked before the session is even read. The account and the actor come from the session. A repeat of the same
// dismissal (same person, same reason) answers changed: false; the database refuses anything else on a closed row.
export async function POST(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizeRecovery()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`recovery-candidate-dismiss:${auth.ctx.userId}`, { limit: 30, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { id } = await params
    return respond(await dismissCandidate(auth.ctx, supabaseAdmin(), auth.area, id, body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
