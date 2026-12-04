import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { authorize } from '@/lib/orders/logistics/http'
import { denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import {
  CONFIRMED_ITEM_COLUMNS, CONFIRMED_ORDER_COLUMNS,
  decodeCursor, encodeCursor, parseLimit, toOrder,
} from '@/lib/orders/confirmed-orders'

// GET /api/orders/logistics/manual-pending?limit=25&cursor=...
// Separate read model for explicitly manual, non-finalized orders only.
// Does NOT change /api/orders/confirmed, visibility cutoff, Shalom or payments.
// It is not connected to the UI yet. Data is read with the caller's RLS client.
export async function GET(request: Request) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const denied = await denyUnlessLogisticsInDatabase(auth.ctx)
    if (denied) return NextResponse.json({ error: denied.error }, { status: denied.status })

    const params = new URL(request.url).searchParams
    const limit = parseLimit(params.get('limit'))
    if (limit === null) return NextResponse.json({ error: 'invalid_limit' }, { status: 400 })
    const cursorRaw = params.get('cursor')
    const cursor = cursorRaw ? decodeCursor(cursorRaw) : null
    if (cursorRaw && !cursor) return NextResponse.json({ error: 'invalid_cursor' }, { status: 400 })

    const { data: found, error: listError } = await auth.ctx.supabase.rpc('pending_manual_carrier_order_ids', {
      p_account_id: auth.ctx.accountId,
      p_cursor_at: cursor?.t ?? null,
      p_cursor_id: cursor?.id ?? null,
      p_page_limit: limit + 1,
    })
    if (listError) {
      console.error('[manual-pending] list RPC unavailable:', listError.code)
      return NextResponse.json({ error: 'manual_pending_unavailable' }, { status: 503 })
    }
    type Found = { order_id: string; manual_agency_name: string; confirmed_at: string; manual_packaging_status: string | null }
    const foundRows = (found ?? []) as Found[]
    const page = foundRows.slice(0, limit)
    const ids = page.map((r) => r.order_id)
    const hasMore = foundRows.length > limit
    if (ids.length === 0) {
      return NextResponse.json({ orders: [], next_cursor: null }, { headers: { 'Cache-Control': 'no-store' } })
    }

    const [orders, items] = await Promise.all([
      auth.ctx.supabase.from('order_confirmations').select(CONFIRMED_ORDER_COLUMNS)
        .eq('account_id', auth.ctx.accountId).in('id', ids),
      auth.ctx.supabase.from('order_confirmation_items').select(CONFIRMED_ITEM_COLUMNS)
        .eq('account_id', auth.ctx.accountId).in('order_id', ids)
        .order('order_id', { ascending: true }).order('line_number', { ascending: true }),
    ])
    if (orders.error || items.error) {
      console.error('[manual-pending] order read error:', orders.error?.code ?? items.error?.code)
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    const byOrder = new Map(((orders.data ?? []) as unknown as Array<Parameters<typeof toOrder>[0]>).map((row) => [row.id, row]))
    const grouped = new Map<string, Parameters<typeof toOrder>[1]>()
    for (const item of (items.data ?? []) as unknown as Parameters<typeof toOrder>[1]) {
      const current = grouped.get(item.order_id) ?? []
      current.push(item)
      grouped.set(item.order_id, current)
    }
    // Fail closed on a missing RLS row instead of silently losing a pending order.
    if (page.some((r) => !byOrder.has(r.order_id))) {
      return NextResponse.json({ error: 'manual_pending_inconsistent' }, { status: 503 })
    }

    const last = page[page.length - 1]
    return NextResponse.json({
      orders: page.map((r) => ({
        ...toOrder(byOrder.get(r.order_id)!, grouped.get(r.order_id) ?? []),
        tracking_mode: 'manual' as const,
        manual_agency_name: r.manual_agency_name,
        // This state is specifically for the manual list; it does NOT call
        // the Shalom order_ui_status read model or rewrite its values.
        manual_tracking_status: r.manual_packaging_status ?? 'pending',
      })),
      next_cursor: hasMore && last ? encodeCursor({ t: last.confirmed_at, id: last.order_id }) : null,
    }, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
