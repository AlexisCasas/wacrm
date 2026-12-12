import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { findLinkableOrders } from '@/lib/orders/recovered-units/service'

// GET ?q=name: existing orders a sale proposal may be linked to.
export async function GET(request: Request) {
  try {
    const ctx = await getCurrentAccount()
    return respond(await findLinkableOrders(ctx, supabaseAdmin(), new URL(request.url).searchParams.get('q')))
  } catch (error) {
    return toErrorResponse(error)
  }
}
