import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize } from '@/lib/orders/logistics/http'
import { denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// "Finalizar pedido" (Inbox, Logistica tab): ADMINISTRATIVE closure of the logistics attention. It is NOT a physical delivery, sends no message and
// never touches Shalom/Olva tracking. The database function close_order_administratively is the authority (role logistics|supervisor of the account,
// validated voucher, not cancelled, one transaction with the return of the conversation to Comercial, idempotent). The browser sends no body.
const CLOSABLE = ['voucher_validated', 'packing', 'ready_for_dispatch']

export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const denied = await denyUnlessLogisticsInDatabase(auth.ctx)
    if (denied) return NextResponse.json({ error: denied.error }, { status: denied.status })
    const { supabase, accountId, userId } = auth.ctx
    const [actor, order, closure, logistics, cancelled] = await Promise.all([
      supabase.from('profiles').select('operational_role').eq('account_id', accountId).eq('user_id', userId).maybeSingle(),
      supabase.from('order_confirmations').select('id').eq('account_id', accountId).eq('id', orderId).maybeSingle(),
      supabase.from('order_admin_closures').select('closed_at').eq('account_id', accountId).eq('order_id', orderId).maybeSingle(),
      supabase.from('order_logistics').select('status, voucher_document_id').eq('account_id', accountId).eq('order_id', orderId).maybeSingle(),
      supabase.from('order_cancellations').select('order_id').eq('account_id', accountId).eq('order_id', orderId).maybeSingle(),
    ])
    if (actor.error || order.error || closure.error || logistics.error || cancelled.error) {
      return NextResponse.json({ error: 'admin_close_unavailable' }, { status: 503 })
    }
    if (!order.data) return NextResponse.json({ error: 'not_found' }, { status: 404 })
    const role = actor.data?.operational_role
    if (role !== 'logistics' && role !== 'supervisor') return NextResponse.json({ error: 'not_authorized' }, { status: 403 })
    let voucherValidated = false
    if (logistics.data?.voucher_document_id && CLOSABLE.includes(logistics.data.status)) {
      const doc = await supabase.from('order_documents').select('status').eq('account_id', accountId).eq('order_id', orderId)
        .eq('id', logistics.data.voucher_document_id).eq('kind', 'voucher').maybeSingle()
      if (doc.error) return NextResponse.json({ error: 'admin_close_unavailable' }, { status: 503 })
      voucherValidated = doc.data?.status === 'validated'
    }
    return NextResponse.json({
      closed: Boolean(closure.data),
      voucher_validated: voucherValidated,
      cancelled: Boolean(cancelled.data),
      can_close: voucherValidated && !closure.data && !cancelled.data,
    }, { headers: { 'Cache-Control': 'no-store' } })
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
    return NextResponse.json({ closed: true, changed: out.changed === true, ...(out.routing ? { routing: out.routing } : {}) },
      { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
