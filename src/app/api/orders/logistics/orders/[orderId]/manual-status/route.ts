import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// STAGED: explicitly OFF by default. Do not enable until end-to-end local QA
// and Shalom regression have passed. No current UI calls this endpoint.
export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    if (process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_STATUS_ENABLED !== 'true') {
      return NextResponse.json({ error: 'manual_status_not_enabled' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const rate = checkRateLimit(`manual-status:${auth.ctx.accountId}:${auth.ctx.userId}`, { limit: 20, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse

    const body = await readJsonObject(request)
    if (!body || (body.action !== 'finalize' && body.action !== 'reopen')) {
      return NextResponse.json({ error: 'invalid_action' }, { status: 400 })
    }
    if (body.action === 'reopen' && (typeof body.reason !== 'string' ||
        body.reason.trim().length === 0 || body.reason.length > 500 ||
        /[\u0000-\u001f\u007f-\u009f]/u.test(body.reason))) {
      return NextResponse.json({ error: 'reason_required' }, { status: 400 })
    }

    // Account and actor are session-derived. Database repeats authorization;
    // reopen is additionally restricted to operational_role=supervisor.
    const { data, error } = await supabaseAdmin().rpc('transition_manual_carrier_status', {
      p_account: auth.ctx.accountId,
      p_actor: auth.ctx.userId,
      p_order: orderId,
      p_action: body.action,
      p_reason: body.action === 'reopen' ? (body.reason as string).trim() : null,
    })
    if (error) {
      if (error.code === '42501') return NextResponse.json({ error: 'not_authorized' }, { status: 403 })
      console.error('[manual-status] RPC failed', error.code)
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    const result = (data ?? {}) as { ok?: boolean; changed?: boolean; status?: string; reason?: string }
    if (result.ok !== true) return NextResponse.json({ error: result.reason ?? 'rejected' }, { status: 409 })
    return NextResponse.json({ changed: result.changed === true, status: result.status },
      { status: 200, headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
