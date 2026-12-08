import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { listNonPickupAssignees } from '@/lib/orders/non-pickup/assignees'
import { refuseNonPickup } from '@/lib/orders/non-pickup/gate'

// GET: colleagues of the same account (Logistics / Supervisor / Collections) a case can be referred to.
export async function GET() {
  try {
    const ctx = await getCurrentAccount()
    const refused = await refuseNonPickup(ctx, supabaseAdmin())
    return respond(refused ?? (await listNonPickupAssignees(ctx, supabaseAdmin())))
  } catch (error) {
    return toErrorResponse(error)
  }
}
