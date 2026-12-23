import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize } from '@/lib/orders/logistics/http'
import { denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { isUuid } from '@/lib/orders/logistics/files'
import { dispatchAdminCloseFollowups, readAdminCloseFollowup } from '@/lib/orders/admin-close-followup'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// Administrative closure, not physical delivery or payment. GET and POST share the SQL eligibility contract.

export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const denied = await denyUnlessLogisticsInDatabase(auth.ctx)
    if (denied) return NextResponse.json({ error: denied.error }, { status: denied.status })
    const { supabase, accountId, userId } = auth.ctx
    const order = await supabase.from('order_confirmations').select('id').eq('account_id', accountId).eq('id', orderId).maybeSingle()
    if (order.error) return NextResponse.json({ error: 'admin_close_unavailable' }, { status: 503 })
    if (!order.data) return NextResponse.json({ error: 'not_found' }, { status: 404 })
    const { data, error } = await supabaseAdmin().rpc('order_admin_close_eligibility', {
      p_account: accountId, p_actor: userId, p_order: orderId,
    })
    if (error?.code === '42501') return NextResponse.json({ error: 'not_authorized' }, { status: 403 })
    if (error || !data || typeof data.can_close !== 'boolean') {
      return NextResponse.json({ error: 'admin_close_unavailable' }, { status: 503 })
    }
    const followup = await readAdminCloseFollowup(accountId, orderId)
    return NextResponse.json(followup === undefined ? data : { ...data, followup_enabled: true, followup }, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}

export async function POST(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const rate = checkRateLimit(`order-admin-close:${auth.ctx.accountId}:${auth.ctx.userId}`, { limit: 10, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    // RLS-scoped preflight: the order must be visible to THIS caller's account.
    const found = await auth.ctx.supabase.from('order_confirmations').select('id').eq('account_id', auth.ctx.accountId).eq('id', orderId).maybeSingle()
    if (found.error) return NextResponse.json({ error: 'admin_close_unavailable' }, { status: 503 })
    if (!found.data) return NextResponse.json({ error: 'not_found' }, { status: 404 })
    const { data, error } = await supabaseAdmin().rpc('close_order_administratively', {
      p_account: auth.ctx.accountId, p_actor: auth.ctx.userId, p_order: orderId,
    })
    if (error) {
      if (error.code === '42501') return NextResponse.json({ error: 'not_authorized' }, { status: 403 })
      console.error('[admin-close] failed:', error.code)
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    const out = (data ?? {}) as { ok?: boolean; changed?: boolean; routing?: string; reason?: string }
    if (out.ok !== true) return NextResponse.json({ error: out.reason ?? 'rejected' }, { status: 409 })
    // Only the request that actually closed the order sends; a repeated or concurrent one gets changed=false.
    if (out.changed === true) await dispatchAdminCloseFollowups({ orderId })
    return NextResponse.json({ closed: true, changed: out.changed === true, ...(out.routing ? { routing: out.routing } : {}) },
      { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
