import { NextResponse } from 'next/server'

import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { respond } from '@/lib/orders/logistics/http'
import { preparePickupNotices } from '@/lib/orders/pickup-notices/service'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// POST /api/orders/pickup-notices/prepare   Records the notices that are due. It never sends.
export async function POST(request: Request) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const ctx = await getCurrentAccount()
    const limit = checkRateLimit(`pickup-notices-prepare:${ctx.accountId}`, { limit: 12, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    return respond(await preparePickupNotices(ctx, supabaseAdmin()))
  } catch (error) {
    return toErrorResponse(error)
  }
}
