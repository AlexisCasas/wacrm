import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { authorize } from '@/lib/orders/logistics/http'
import { denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { isUuid } from '@/lib/orders/logistics/files'
import { resolveTrackingMode } from '@/lib/orders/tracking-mode'
import { isValidTrackingModeRecord } from '@/lib/orders/tracking-mode-validation'

// READ ONLY, unmounted by existing UI. No POST/PUT route until manual mode cannot
// activate Shalom polling and packaging has its own validated manual pathway.
// Never infer manual tracking from the free-text 'agency' on an order.
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })

    const denied = await denyUnlessLogisticsInDatabase(auth.ctx)
    if (denied) return NextResponse.json({ error: denied.error }, { status: denied.status })

    // Establish ownership with the caller's client and RLS before reading optional config.
    const { data: order, error: orderError } = await auth.ctx.supabase
      .from('order_confirmations').select('id')
      .eq('account_id', auth.ctx.accountId).eq('id', orderId).maybeSingle()
    if (orderError) return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    if (!order) return NextResponse.json({ error: 'not_found' }, { status: 404 })

    const { data, error } = await auth.ctx.supabase
      .from('order_tracking_modes').select('tracking_mode, manual_agency_name')
      .eq('account_id', auth.ctx.accountId).eq('order_id', orderId).maybeSingle()
    // Fail closed if the migration is absent or the read fails: no silent falsification.
    if (error) return NextResponse.json({ error: 'tracking_mode_unavailable' }, { status: 503 })
    // A missing optional row means Shalom; a present but inconsistent row does not.
    // Never expose Shalom actions for a broken manual-carrier record.
    if (!isValidTrackingModeRecord(data)) {
      return NextResponse.json({ error: 'tracking_mode_inconsistent' }, { status: 503 })
    }
    return NextResponse.json(resolveTrackingMode(data), { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
