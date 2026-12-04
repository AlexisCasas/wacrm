import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, respond } from '@/lib/orders/logistics/http'
import { MAX_DOCUMENT_BYTES, UPLOAD_RATE_LIMIT } from '@/lib/orders/logistics/constants'
import { listManualPackagingEvidence, uploadManualPackagingEvidence } from '@/lib/orders/manual-packaging-evidence'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// Packed-parcel photo, manual agencies only. Session-derived account/user/role.
// Upload is OFF unless the manual WRITE and PACKAGING server flags are both true.
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    return respond(await listManualPackagingEvidence(auth.ctx, orderId))
  } catch (error) { return toErrorResponse(error) }
}

export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    if (process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true' ||
        process.env.WACRM_MANUAL_CARRIER_PACKAGING_ENABLED !== 'true') {
      return NextResponse.json({ error: 'manual_packaging_evidence_not_enabled' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const rate = checkRateLimit(`manual-packaging-evidence:${auth.ctx.userId}`, UPLOAD_RATE_LIMIT)
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const length = Number(request.headers.get('content-length') ?? 0)
    if (Number.isFinite(length) && length > MAX_DOCUMENT_BYTES + 65536) {
      return NextResponse.json({ error: 'file_too_large' }, { status: 413 })
    }
    let form: FormData
    try { form = await request.formData() } catch {
      return NextResponse.json({ error: 'invalid_form' }, { status: 400 })
    }
    const file = form.get('file')
    const key = form.get('request_key')
    if (!(file instanceof File)) return NextResponse.json({ error: 'file_required' }, { status: 400 })
    if (file.size > MAX_DOCUMENT_BYTES) return NextResponse.json({ error: 'file_too_large' }, { status: 413 })
    if (typeof key !== 'string') return NextResponse.json({ error: 'invalid_request_key' }, { status: 400 })
    const { orderId } = await params
    return respond(await uploadManualPackagingEvidence(auth.ctx, supabaseAdmin(), {
      orderId, fileName: file.name, requestKey: key, bytes: new Uint8Array(await file.arrayBuffer()),
    }))
  } catch (error) { return toErrorResponse(error) }
}
