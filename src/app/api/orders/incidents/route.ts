import { toErrorResponse } from '@/lib/auth/account'
import { authorizeIncidents, listIncidents } from '@/lib/orders/incidents/inbox'
import { respond } from '@/lib/orders/logistics/http'

// GET /api/orders/incidents?status=&type=&priority=&assignee=me|none|<uuid>&q=<order reference>&limit=&cursor=
// The logistics incidents inbox (F3-01C). READ-ONLY, caller's client (row-level security), server-side keyset pagination (max 50 per page).
export async function GET(request: Request) {
  try {
    const auth = await authorizeIncidents()
    if (!auth.ok) return auth.response
    return respond(await listIncidents(auth.ctx, new URL(request.url).searchParams))
  } catch (error) {
    return toErrorResponse(error)
  }
}
