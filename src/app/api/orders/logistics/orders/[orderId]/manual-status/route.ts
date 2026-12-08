import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject } from '@/lib/orders/logistics/http'
import { denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// Read-only state for manual orders. Shalom orders are rejected.
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const denied = await denyUnlessLogisticsInDatabase(auth.ctx)
    if (denied) return NextResponse.json({ error: denied.error }, { status: denied.status })

    const { data: order, error: orderError } = await auth.ctx.supabase
      .from('order_confirmations').select('id').eq('account_id', auth.ctx.accountId)
      .eq('id', orderId).maybeSingle()
    if (orderError) return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    if (!order) return NextResponse.json({ error: 'not_found' }, { status: 404 })

    const [mode, packing, actor, dispatch] = await Promise.all([
      auth.ctx.supabase.from('order_tracking_modes').select('tracking_mode')
        .eq('account_id', auth.ctx.accountId).eq('order_id', orderId).maybeSingle(),
      auth.ctx.supabase.from('order_manual_carrier_packaging').select('status')
        .eq('account_id', auth.ctx.accountId).eq('order_id', orderId).maybeSingle(),
      auth.ctx.supabase.from('profiles').select('operational_role')
        .eq('account_id', auth.ctx.accountId).eq('user_id', auth.ctx.userId).maybeSingle(),
      // The UI should not enable Procesado for a subsequently withdrawn boleta.
      // The transition RPC independently re-checks the same rule under lock.
      auth.ctx.supabase.from('order_manual_carrier_receipt_dispatches').select('document_id,message_row_id,resolution')
        .eq('account_id', auth.ctx.accountId).eq('order_id', orderId)
        .eq('status', 'sent').limit(30),
    ])
    if (mode.error || packing.error || actor.error || dispatch.error) {
      return NextResponse.json({ error: 'manual_status_unavailable' }, { status: 503 })
    }
    if (mode.data?.tracking_mode !== 'manual') {
      return NextResponse.json({ error: 'manual_mode_required' }, { status: 409 })
    }
    // FIX-02: a restarted cycle is "before packaging" for every consumer of this endpoint.
    const stored = packing.data?.status ?? 'pending'
    const status = stored === 'restarted' ? 'pending' : stored
    if (!['pending', 'packing', 'processed', 'finalized'].includes(status)) {
      return NextResponse.json({ error: 'manual_status_inconsistent' }, { status: 503 })
    }
    const sentIds = [...new Set((dispatch.data ?? []).map((d) => d.document_id))]
    let canProcess = false
    if (sentIds.length > 0 && ['pending', 'packing'].includes(status)) {
      const withdrawals = await auth.ctx.supabase.from('order_manual_carrier_document_withdrawals')
        .select('document_id').eq('account_id', auth.ctx.accountId).in('document_id', sentIds)
      if (withdrawals.error) {
        return NextResponse.json({ error: 'manual_status_unavailable' }, { status: 503 })
      }
      const withdrawnIds = new Set((withdrawals.data ?? []).map((d) => d.document_id))
      const candidates = (dispatch.data ?? []).filter((d) => !withdrawnIds.has(d.document_id))
      const messageIds = [...new Set(candidates.map((d) => d.message_row_id).filter((id): id is string => typeof id === 'string'))]
      let delivered = new Set<string>()
      if (messageIds.length > 0) {
        const result = await supabaseAdmin().from('messages').select('id')
          .eq('account_id', auth.ctx.accountId).in('id', messageIds).in('status', ['delivered', 'read'])
        if (result.error) return NextResponse.json({ error: 'manual_status_unavailable' }, { status: 503 })
        delivered = new Set((result.data ?? []).map((m) => m.id))
      }
      canProcess = candidates.some((d) => d.resolution === 'confirmed_sent' ||
        (typeof d.message_row_id === 'string' && delivered.has(d.message_row_id)))
    }
    return NextResponse.json({
      status,
      can_reopen: actor.data?.operational_role === 'supervisor',
      can_process: canProcess,
      restarted: stored === 'restarted',
    }, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}

// Both write flags must be enabled for manual status transitions.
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
    if (!body || !['process', 'finalize', 'reopen'].includes(String(body.action))) {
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
