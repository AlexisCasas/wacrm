import { toErrorResponse } from '@/lib/auth/account'
import { authorizePolicyRules, listPolicyRules } from '@/lib/orders/incidents/policy-rules'
import { respond } from '@/lib/orders/logistics/http'

// GET /api/orders/incidents/policy-rules   The six rules that wait for a decision, with their criterion and status. Owner/admin only.
export async function GET() {
  try {
    const auth = await authorizePolicyRules()
    if (!auth.ok) return auth.response
    return respond(await listPolicyRules(auth.ctx))
  } catch (error) {
    return toErrorResponse(error)
  }
}
