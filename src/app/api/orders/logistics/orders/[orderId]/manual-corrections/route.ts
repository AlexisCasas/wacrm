import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { authorize, respond } from '@/lib/orders/logistics/http'
import { denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { listManualCorrections } from '@/lib/orders/manual-carrier-corrections'

// Read-only history of receipt withdrawals and packaging restarts. Writes nothing.
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const denied = await denyUnlessLogisticsInDatabase(auth.ctx)
    if (denied) return NextResponse.json({ error: denied.error }, { status: denied.status })
    const { orderId } = await params
    return respond(await listManualCorrections(auth.ctx, orderId))
  } catch (error) {
    return toErrorResponse(error)
  }
}
