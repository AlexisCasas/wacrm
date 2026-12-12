import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorizePolicyRules, savePolicyRule } from '@/lib/orders/incidents/policy-rules'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// PUT /api/orders/incidents/policy-rules/[code]   Save the criterion of one rule and, only with its approval, switch it on or off.
export async function PUT(request: Request, { params }: { params: Promise<{ code: string }> }) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const auth = await authorizePolicyRules()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`policy-rules-save:${auth.ctx.userId}`, { limit: 30, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { code } = await params
    return respond(await savePolicyRule(auth.ctx, supabaseAdmin(), code, body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
