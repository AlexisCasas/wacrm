import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorizeIncidents, runIncidentAction } from '@/lib/orders/incidents/inbox'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// POST /api/orders/incidents/[id]/actions   { action: take|assign|resolve|reopen|evidence, request_key, expected_version, ... }
// The only write path of the inbox. The account and the actor come from the session; the F3-01A function re-validates them, the transition and the
// version inside the database. A stale version is a 409: the client reloads, nothing is retried for it.
// Only the application's own origin may call it, with a JSON body (same-origin.ts); that is checked before the session is even read.
export async function POST(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizeIncidents()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`incident-actions:${auth.ctx.userId}`, { limit: 60, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { id } = await params
    return respond(await runIncidentAction(auth.ctx, supabaseAdmin(), id, body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
