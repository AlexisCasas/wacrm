import { NextResponse } from 'next/server'

import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { hasMinRole } from '@/lib/auth/roles'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { LIST_EXCLUSION_TABLE, resolveConfirmedOrdersAccess, UUID } from '@/lib/orders/confirmed-orders'
import { visibleOrdersFilter } from '@/lib/orders/visible-orders'

// POST /api/orders/confirmed/:orderId/exclusion   Removes one order from the "Pedidos confirmados" LIST of the caller's account (ORD-CANCEL-UI-01).
//
// This is NOT a cancellation. The only write is one row in confirmed_order_list_exclusions (who, when). The order, its items, payments, logistics,
// shipment, conversation and contact are not touched, nothing is sent and no other module reads that table.
// Authority (server side): session + agent or higher + logistics_mvp_enabled + operational area supervisor / logistics; the account is the
// session's one and the body is never read. The order is looked up with the CALLER's client (RLS + explicit account filter); an order of another
// account, an unknown id or one hidden by the account's visibility cutoff is "not found". Repeating the call is a no-op that keeps the first row.
export async function POST(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const ctx = await getCurrentAccount()

    const access = await resolveConfirmedOrdersAccess(ctx)
    if (access.kind === 'disabled') return NextResponse.json({ error: 'feature_disabled' }, { status: 403 })
    if (access.kind === 'forbidden' || !hasMinRole(ctx.role, 'agent')) {
      return NextResponse.json({ error: 'operational_role_required' }, { status: 403 })
    }

    const { orderId } = await params
    if (!UUID.test(orderId)) return NextResponse.json({ error: 'invalid order' }, { status: 400 })

    let lookup = ctx.supabase.from('order_confirmations').select('id').eq('account_id', ctx.accountId).eq('id', orderId)
    lookup = (await visibleOrdersFilter(ctx.accountId, access.visibleFrom))(lookup)
    const { data: order, error: lookupError } = await lookup.maybeSingle()
    if (lookupError) {
      console.error('[orders] list exclusion lookup failed:', lookupError.code)
      return NextResponse.json({ error: 'Could not remove the order from the list' }, { status: 500 })
    }
    if (!order) return NextResponse.json({ error: 'order_not_found' }, { status: 404 })

    // Service role: members have no write grant on this table. ON CONFLICT DO NOTHING = idempotent (double click, retry, two operators).
    const { error } = await supabaseAdmin()
      .from(LIST_EXCLUSION_TABLE)
      .upsert({ account_id: ctx.accountId, order_id: orderId, excluded_by: ctx.userId }, { onConflict: 'account_id,order_id', ignoreDuplicates: true })
    if (error) {
      console.error('[orders] list exclusion failed:', error.code)
      return NextResponse.json({ error: 'Could not remove the order from the list' }, { status: 500 })
    }
    return NextResponse.json({ excluded: true }, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
