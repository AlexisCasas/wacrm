import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { respond } from '@/lib/orders/logistics/http'
import { identifyCandidatesNow } from '@/lib/orders/recovery-candidates/identify'
import { authorizeRecovery } from '@/lib/orders/recovery-candidates/service'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// POST: evaluate a bounded batch of orders as recovery candidates, only when a person asks. Same gate as the inbox.
export async function POST(request: Request) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizeRecovery()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`recovery-identify:${auth.ctx.userId}`, { limit: 3, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    return respond(await identifyCandidatesNow(auth.ctx, supabaseAdmin()))
  } catch (error) {
    return toErrorResponse(error)
  }
}
