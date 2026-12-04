import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject, respond } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { sendManualPackagingTemplate } from '@/lib/orders/manual-packaging-send'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// OFF BY DEFAULT. Must not enable until full isolated local QA + Shalom
// regression, including Meta mocked sends, idempotency and header variants.
// This route has no existing UI consumer.
export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    if (process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_PACKAGING_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_SEND_ENABLED !== 'true') {
      return NextResponse.json({ error: 'manual_send_not_enabled' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const limit = checkRateLimit(`manual-packaging-send:${auth.ctx.accountId}:${auth.ctx.userId}`,
      { limit: 10, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const input = await readJsonObject(request)
    if (!input || typeof input.request_key !== 'string') {
      return NextResponse.json({ error: 'invalid_request_key' }, { status: 400 })
    }
    return respond(await sendManualPackagingTemplate(
      auth.ctx, supabaseAdmin(), orderId, input.request_key, undefined, undefined,
      typeof input.evidence_id === 'string' ? input.evidence_id : undefined))
  } catch (error) {
    return toErrorResponse(error)
  }
}
