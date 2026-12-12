import { toErrorResponse, getCurrentAccount } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { readNonPickupCases } from '@/lib/orders/non-pickup/read-service'

// GET /api/orders/non-pickup?filter=active|review_offer|abandonment_review|resolved|requires_review&status=&assignee=&carrier=&q=&from=&to=&limit=&cursor=
// Read-only, disabled by default. Account and permissions are resolved on server.
export async function GET(request: Request) {
  try {
    const ctx = await getCurrentAccount()
    return respond(await readNonPickupCases(ctx, supabaseAdmin(), new URL(request.url).searchParams))
  } catch (error) {
    return toErrorResponse(error)
  }
}
