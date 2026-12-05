import { NextResponse } from 'next/server'
import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'
import { openNonPickupCase } from '@/lib/orders/non-pickup/open-case-service'

// Server-side session identity, CSRF, rate limits and atomic SQL case creation.
export async function POST(request: Request) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const ctx = await getCurrentAccount()
    const rate = checkRateLimit(`non-pickup-open:${ctx.userId}`, { limit: 30, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    return respond(await openNonPickupCase(ctx, supabaseAdmin(), body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
