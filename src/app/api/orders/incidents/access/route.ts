import { NextResponse } from 'next/server'

import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { resolveIncidentAccess } from '@/lib/orders/incidents/inbox'

// GET /api/orders/incidents/access   Whether the UI shows the "Auditoría logística" entry. Hiding it is a convenience: every endpoint enforces the
// same rules again. Fail-closed (anything other than a clear yes means `inbox: false`); 401 without a session.
export async function GET() {
  try {
    const access = await resolveIncidentAccess(await getCurrentAccount())
    return NextResponse.json({ inbox: access.kind === 'ok' }, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}
