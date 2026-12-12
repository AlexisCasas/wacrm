import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorizeAdvance } from '@/lib/orders/advances/http'
import { listAdvances } from '@/lib/orders/advances/service'
import { respondPayment } from '@/lib/orders/payments/http'

// D03 tray: orders with a cancellation, late-cancellation request or not-picked-up case. Logistics, Supervisor, Collections.
export async function GET(request: Request) {
  try {
    const auth = await authorizeAdvance()
    if (!auth.ok) return auth.response
    const query = new URL(request.url).searchParams
    return respondPayment(await listAdvances(auth.ctx, supabaseAdmin(), query.get('filter'), query.get('after')))
  } catch (error) {
    return toErrorResponse(error)
  }
}
