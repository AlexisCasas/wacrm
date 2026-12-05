import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject, respond } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { restartManualCarrierPackaging } from '@/lib/orders/manual-carrier-corrections'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// OLVA-FIX-02. OFF by default. Returns a manual order to "before packaging" with a mandatory reason.
// Restarting an order whose template WAS already sent (Procesado) needs its own flag and a Supervisor.
export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    if (process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED !== 'true') {
      return NextResponse.json({ error: 'manual_packaging_restart_not_enabled' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const limit = checkRateLimit(`manual-packaging-restart:${auth.ctx.accountId}:${auth.ctx.userId}`,
      { limit: 10, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_request' }, { status: 400 })
    const acknowledgeSent = body.acknowledge_sent_message === true
    if (acknowledgeSent && process.env.WACRM_MANUAL_CARRIER_PROCESSED_RESTART_ENABLED !== 'true') {
      return NextResponse.json({ error: 'manual_processed_restart_not_enabled' }, { status: 403 })
    }
    return respond(await restartManualCarrierPackaging(auth.ctx, supabaseAdmin(), {
      orderId, requestKey: body.request_key, reason: body.reason, acknowledgeSent,
    }))
  } catch (error) {
    return toErrorResponse(error)
  }
}
