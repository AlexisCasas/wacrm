import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorizePolicyRules, simulatePolicyRule } from '@/lib/orders/incidents/policy-rules'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// POST /api/orders/incidents/policy-rules/[code]/simulate   What the rule WOULD open with a proposed criterion. Creates nothing.
// POST because the criterion is a body; it reads a lot, so it is limited per account.
export async function POST(request: Request, { params }: { params: Promise<{ code: string }> }) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizePolicyRules()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`policy-rules-simulate:${auth.ctx.accountId}`, { limit: 12, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { code } = await params
    return respond(await simulatePolicyRule(auth.ctx, supabaseAdmin(), code, body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
