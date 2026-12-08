import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorizePolicyRules, simulateEngineRule } from '@/lib/orders/incidents/policy-rules'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { respond } from '@/lib/orders/logistics/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// POST /api/orders/incidents/engine-rules/[code]/simulate   What an existing detector WOULD open now. Creates nothing, enables nothing.
// No body: these rules have no criterion to propose. It reads a lot, so it is limited per account.
export async function POST(request: Request, { params }: { params: Promise<{ code: string }> }) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizePolicyRules()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`policy-rules-simulate:${auth.ctx.accountId}`, { limit: 12, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const { code } = await params
    return respond(await simulateEngineRule(auth.ctx, supabaseAdmin(), code))
  } catch (error) {
    return toErrorResponse(error)
  }
}
