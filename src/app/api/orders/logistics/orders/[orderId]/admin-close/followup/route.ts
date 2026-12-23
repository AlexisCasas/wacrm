import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize } from '@/lib/orders/logistics/http'
import { denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'
import { dispatchAdminCloseFollowups, readAdminCloseFollowup } from '@/lib/orders/admin-close-followup'

// "Reintentar envío" of the offers flow of an administratively closed order. The database refuses anything already sent or unconfirmed.
export async function POST(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const rate = checkRateLimit(`order-admin-close:${auth.ctx.accountId}:${auth.ctx.userId}`, { limit: 10, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const denied = await denyUnlessLogisticsInDatabase(auth.ctx)
    if (denied) return NextResponse.json({ error: denied.error }, { status: denied.status })
    const { supabase, accountId, userId } = auth.ctx
    const found = await supabase.from('order_confirmations').select('id').eq('account_id', accountId).eq('id', orderId).maybeSingle()
    if (found.error) return NextResponse.json({ error: 'admin_close_unavailable' }, { status: 503 })
    if (!found.data) return NextResponse.json({ error: 'not_found' }, { status: 404 })
    // Same authority as closing: Logistics or Supervisor of the account.
    const { data, error } = await supabaseAdmin().rpc('order_admin_close_eligibility', { p_account: accountId, p_actor: userId, p_order: orderId })
    if (error?.code === '42501') return NextResponse.json({ error: 'not_authorized' }, { status: 403 })
    if (error || !data) return NextResponse.json({ error: 'admin_close_unavailable' }, { status: 503 })
    if (data.closed !== true) return NextResponse.json({ error: 'order_not_closed' }, { status: 409 })
    await dispatchAdminCloseFollowups({ orderId, manual: true })
    const followup = await readAdminCloseFollowup(accountId, orderId)
    return NextResponse.json({ followup: followup ?? null }, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
