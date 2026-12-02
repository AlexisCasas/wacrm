import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorizeLateCancellations, searchOrders } from '@/lib/orders/late-cancellation/service'
import { respond } from '@/lib/orders/logistics/http'

// GET /api/orders/late-cancellations/orders?q=<customer name or order reference, 2+ characters>
// Orders of the caller's account (at most 10) with the state the screen shows. READ-ONLY; the eligibility it reports is a preview: the database
// decides again when the request is registered. The service role is used for ONE read: whether the orders the caller can already read are finalised
// (order_finalizations has no grant for signed-in users).
export async function GET(request: Request) {
  try {
    const auth = await authorizeLateCancellations()
    if (!auth.ok) return auth.response
    return respond(await searchOrders(auth.ctx, supabaseAdmin(), auth.visibleFrom, new URL(request.url).searchParams))
  } catch (error) {
    return toErrorResponse(error)
  }
}
