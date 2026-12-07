import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { REQUEST_KEY_PATTERN } from '@/lib/orders/logistics/constants'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

/** Manual carriers only. DB-only transition, never calls Meta or sends a template. */
export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    if (process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_PACKAGING_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_CONFIRM_ENABLED !== 'true') {
      return NextResponse.json({ error: 'manual_confirmation_not_enabled' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const rate = checkRateLimit(`manual-packaging-confirm:${auth.ctx.accountId}:${auth.ctx.userId}`, {
      limit: 10, windowMs: 60_000,
    })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const body = await readJsonObject(request)
    const key = body?.request_key
    const chatPhotoAttested = body?.chat_photo_attested === true
    if (typeof key !== 'string' || !REQUEST_KEY_PATTERN.test(key)) {
      return NextResponse.json({ error: 'invalid_request_key' }, { status: 400 })
    }
    if (!chatPhotoAttested) return NextResponse.json({ error: 'chat_photo_attestation_required' }, { status: 400 })
    // The worker attests to sending a photo in chat; WhatsApp delivery is not verified here.
    // Order, actor, receipt, status and concurrency are validated by the database.
    const { data, error } = await supabaseAdmin().rpc('confirm_manual_carrier_packaging', {
      p_account: auth.ctx.accountId,
      p_actor: auth.ctx.userId,
      p_order: orderId,
      p_evidence: null,
      p_request_key: key,
    })
    if (error) {
      if (error.code === '42501') return NextResponse.json({ error: 'not_found' }, { status: 404 })
      console.error('[manual-packaging-confirm] rpc failed:', error.code)
      return NextResponse.json({ error: 'confirmation_unavailable' }, { status: 503 })
    }
    const result = (data ?? {}) as { ok?: boolean; reason?: string; confirmation_id?: string; replay?: boolean }
    if (result.ok !== true || !result.confirmation_id) {
      return NextResponse.json({ error: result.reason ?? 'confirmation_refused' }, { status: 409 })
    }
    return NextResponse.json({
      status: 'confirmed', order_status: 'processed',
      confirmation_id: result.confirmation_id, replay: result.replay === true,
    }, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
