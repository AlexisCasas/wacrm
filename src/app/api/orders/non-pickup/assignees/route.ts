import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { listAssignees } from '@/lib/orders/incidents/inbox'
import { respond } from '@/lib/orders/logistics/http'
import { refuseNonPickup } from '@/lib/orders/non-pickup/gate'

// GET: colleagues of the same account (Logistics / Supervisor) a case can be referred to.
export async function GET() {
  try {
    const ctx = await getCurrentAccount()
    const refused = await refuseNonPickup(ctx, supabaseAdmin())
    return respond(refused ?? (await listAssignees(ctx)))
  } catch (error) {
    return toErrorResponse(error)
  }
}
