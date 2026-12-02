import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { authorizeRecovery, dismissCandidate } from '@/lib/orders/recovery-candidates/service'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// POST /api/orders/recovery-candidates/[id]/dismiss   { reason }
// The only write of the inbox: dismiss_recovery_candidate (F3-04A). It says nothing about the order: it does not cancel, reserve, resell, refund or message.
// Refused (403 dismiss_not_authorized) for EVERY area today: who may set a candidate aside is a pending decision, so the authorised list is empty in code
// and the deployment variable alone grants nothing (service.ts).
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
