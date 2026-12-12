import { toErrorResponse } from '@/lib/auth/account'
import { authorizeIncidents, listAssignees } from '@/lib/orders/incidents/inbox'
import { respond } from '@/lib/orders/logistics/http'

// GET /api/orders/incidents/assignees   logistics / supervisor members of the caller's account: the "responsible" filter and the assign control.
export async function GET() {
  try {
    const auth = await authorizeIncidents()
    if (!auth.ok) return auth.response
    return respond(await listAssignees(auth.ctx))
  } catch (error) {
    return toErrorResponse(error)
  }
}
