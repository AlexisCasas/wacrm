import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { getCaseLedger } from '@/lib/orders/recovered-units/service'

// D04. GET ?case_id=: advance, refund, expenses and milestones of one returned case, each apart. Read only.
export async function GET(request: Request) {
  try {
    const ctx = await getCurrentAccount()
    return respond(await getCaseLedger(ctx, supabaseAdmin(), new URL(request.url).searchParams.get('case_id')))
  } catch (error) {
    return toErrorResponse(error)
  }
}
