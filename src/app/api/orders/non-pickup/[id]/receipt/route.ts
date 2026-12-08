import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { readReturnReceipt } from '@/lib/orders/non-pickup/return-service'

// GET: short-lived signed link to the physical-return evidence of a case.
export async function GET(_request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const ctx = await getCurrentAccount()
    const { id } = await params
    return respond(await readReturnReceipt(ctx, supabaseAdmin(), id))
  } catch (error) {
    return toErrorResponse(error)
  }
}
