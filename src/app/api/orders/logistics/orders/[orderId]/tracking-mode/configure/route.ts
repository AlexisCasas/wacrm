import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { isManualTrackingWriteEnabled, parseTrackingConfiguration } from '@/lib/orders/manual-tracking-configuration'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// Called by the tracking selector in Pedidos confirmados (manual-tracking-selector.tsx). Gated by the
// runtime WACRM_MANUAL_CARRIER_WRITE_ENABLED flag; the database RPC re-checks role (logistics/supervisor),
// refuses changes once packaging started or a Shalom shipment exists.
export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    // Independent rollout gate checked before any service-role query/mutation.
    if (!isManualTrackingWriteEnabled()) {
      return NextResponse.json({ error: 'manual_tracking_not_enabled' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const limit = checkRateLimit(`manual-tracking-config:${auth.ctx.accountId}:${auth.ctx.userId}`, { limit: 20, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse

    const input = parseTrackingConfiguration(await readJsonObject(request))
    if (!input.ok) return NextResponse.json({ error: input.error }, { status: input.status })

    // Double-check order visibility using the caller's own RLS-scoped client.
    const { data: order, error: orderError } = await auth.ctx.supabase
      .from('order_confirmations').select('id')
      .eq('account_id', auth.ctx.accountId).eq('id', orderId).maybeSingle()
    if (orderError) return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    if (!order) return NextResponse.json({ error: 'not_found' }, { status: 404 })

    // Database RPC validates caller/role again, serializes the order and refuses
    // changes after packaging or when a Shalom shipment already exists.
    const { data, error } = await supabaseAdmin().rpc('configure_order_tracking_mode', {
      p_account: auth.ctx.accountId,
      p_actor: auth.ctx.userId,
      p_order: orderId,
      p_mode: input.body.trackingMode,
      p_manual_agency_name: input.body.agencyName,
    })
    if (error) {
      if (error.code === '42501') return NextResponse.json({ error: 'not_found' }, { status: 404 })
      // Manual packaging already started: the DB trigger trg_prevent_mode_change_after_manual_packaging refuses the change
      // (check_violation). Same contract as the RPC reason path below: 409 packaging_already_started. The mode is untouched.
      if (error.code === '23514' && String(error.message ?? '').includes('manual_packaging_already_started')) {
        return NextResponse.json({ error: 'packaging_already_started' }, { status: 409 })
      }
      console.error('[manual-tracking] configure failed:', error.code)
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    const outcome = (data ?? {}) as { ok?: boolean; changed?: boolean; tracking_mode?: string; reason?: string }
    if (outcome.ok !== true) {
      const reason = outcome.reason ?? 'rejected'
      const status = reason.startsWith('invalid_') || reason === 'agency_not_allowed_for_shalom' ? 400 : 409
      return NextResponse.json({ error: reason }, { status })
    }
    return NextResponse.json({ tracking_mode: outcome.tracking_mode, changed: outcome.changed === true }, {
      status: 200, headers: { 'Cache-Control': 'no-store' },
    })
  } catch (error) {
    return toErrorResponse(error)
  }
}
