import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject, respond } from '@/lib/orders/logistics/http'
import { isUuid } from '@/lib/orders/logistics/files'
import { sendManualCarrierReceipt } from '@/lib/orders/manual-carrier-receipt-send'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// NOT ENABLED IN PRODUCTION. Both manual write and document-send must be
// explicitly enabled only in isolated QA after reviewing the full workflow.
export async function POST(request: Request, { params }: {
  params: Promise<{orderId: string; documentId: string}>
}) {
  try {
    if (process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED !== 'true') {
      return NextResponse.json({error:'manual_receipt_send_not_enabled'},{status:403})
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const {orderId,documentId} = await params
    if (!isUuid(orderId) || !isUuid(documentId)) {
      return NextResponse.json({error:'invalid_id'},{status:400})
    }
    const rate = checkRateLimit(`manual-receipt-send:${auth.ctx.accountId}:${auth.ctx.userId}`,
      {limit:10,windowMs:60_000})
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const body = await readJsonObject(request)
    if (!body || typeof body.request_key !== 'string') {
      return NextResponse.json({error:'invalid_request_key'},{status:400})
    }
    return respond(await sendManualCarrierReceipt(
      auth.ctx,supabaseAdmin(),orderId,documentId,body.request_key))
  } catch(err) {return toErrorResponse(err)}
}
