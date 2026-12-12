import { toErrorResponse } from '@/lib/auth/account'
import { authorizeIncidents, getIncidentDetail } from '@/lib/orders/incidents/inbox'
import { respond } from '@/lib/orders/logistics/http'

// GET /api/orders/incidents/[id]   one incident with its order summary, evidence and history. Unknown, foreign and invisible ids all answer 404.
export async function GET(_request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const auth = await authorizeIncidents()
    if (!auth.ok) return auth.response
    const { id } = await params
    return respond(await getIncidentDetail(auth.ctx, auth.area, id))
  } catch (error) {
    return toErrorResponse(error)
  }
}
