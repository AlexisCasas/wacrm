import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorizeAdvance } from '@/lib/orders/advances/http'

// Navigation only: whether to show «Adelantos». A missing table, row or read error all mean no.
export async function GET() {
  try {
    const auth = await authorizeAdvance()
    if (!auth.ok) return NextResponse.json({ allowed: false }, { headers: { 'Cache-Control': 'no-store' } })
    const { data, error } = await supabaseAdmin().from('order_advance_settings').select('enabled').eq('account_id', auth.ctx.accountId).maybeSingle()
    const allowed = !error && (data as { enabled?: boolean } | null)?.enabled === true
    return NextResponse.json({ allowed }, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
