import { NextResponse } from 'next/server'

import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { respond } from '@/lib/orders/logistics/http'
import { readJsonObject } from '@/lib/orders/payments/http'
import { applyCaseRecord, applyRecoveredUnitAction, CASE_RECORD_ACTIONS, listRecoveredUnits } from '@/lib/orders/recovered-units/service'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// D04. GET: returned parcels and recovered units. POST { action: verify|reserve|release|propose, ... } or a record about the case
// { action: customer_returned|customer_dismissed|expense|void_expense, ... }. No action sells or charges anything.
export async function GET(request: Request) {
  try {
    const ctx = await getCurrentAccount()
    return respond(await listRecoveredUnits(ctx, supabaseAdmin(), new URL(request.url).searchParams.get('after')))
  } catch (error) {
    return toErrorResponse(error)
  }
}

export async function POST(request: Request) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const ctx = await getCurrentAccount()
    const rate = checkRateLimit(`recovered-units:${ctx.userId}`, { limit: 30, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_request' }, { status: 400 })
    if ((CASE_RECORD_ACTIONS as readonly unknown[]).includes(body.action)) return respond(await applyCaseRecord(ctx, supabaseAdmin(), body))
    return respond(await applyRecoveredUnitAction(ctx, supabaseAdmin(), body))
  } catch (error) {
    return toErrorResponse(error)
  }
}
