import { NextResponse } from 'next/server'
import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { CONFIRMED_ORDER_COLUMNS, CONFIRMED_ITEM_COLUMNS, UUID, resolveConfirmedOrdersAccess, toOrder } from '@/lib/orders/confirmed-orders'
import { readListUiStatus } from '@/lib/orders/list-ui-status'
import { readListTrackingAgency } from '@/lib/orders/list-tracking-agency'
import { visibleOrdersFilter } from '@/lib/orders/visible-orders'

// Read-only exact order deep link, preserving role/account/RLS and visible_from restrictions.
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const { orderId } = await params
    if (!UUID.test(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const ctx = await getCurrentAccount()
    const access = await resolveConfirmedOrdersAccess(ctx)
    if (access.kind === 'disabled') return NextResponse.json({ error: 'feature_disabled' }, { status: 403 })
    if (access.kind === 'forbidden') return NextResponse.json({ error: 'operational_role_required' }, { status: 403 })

    let query = ctx.supabase.from('order_confirmations').select(CONFIRMED_ORDER_COLUMNS)
      .eq('account_id', ctx.accountId).eq('id', orderId)
    query = (await visibleOrdersFilter(ctx.accountId, access.visibleFrom))(query)
    const { data: row, error } = await query.maybeSingle()
    if (error) return NextResponse.json({ error: 'order_lookup_failed' }, { status: 500 })
    if (!row) return NextResponse.json({ error: 'order_not_found' }, { status: 404 })

    const { data: items, error: itemsError } = await ctx.supabase
      .from('order_confirmation_items').select(CONFIRMED_ITEM_COLUMNS)
      .eq('account_id', ctx.accountId).eq('order_id', orderId)
      .order('line_number', { ascending: true })
    if (itemsError) return NextResponse.json({ error: 'order_items_failed' }, { status: 500 })
    const [statuses, tracking] = await Promise.all([
      readListUiStatus(ctx.supabase, ctx.accountId, [orderId]),
      readListTrackingAgency(ctx.supabase, ctx.accountId, [orderId]),
    ])
    return NextResponse.json({ order: {
      ...toOrder(row as Parameters<typeof toOrder>[0], (items ?? []) as Parameters<typeof toOrder>[1]),
      ui_status: statuses.get(orderId) ?? null,
      tracking: tracking.get(orderId) ?? null,
    } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
