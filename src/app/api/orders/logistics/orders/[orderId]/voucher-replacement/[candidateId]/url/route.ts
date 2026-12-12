import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { ORDER_DOCS_BUCKET, SIGNED_URL_TTL_SECONDS } from '@/lib/orders/logistics/constants'
import { isUuid } from '@/lib/orders/logistics/files'
import { authorize } from '@/lib/orders/logistics/http'

// Only the owning account's logistics personnel can preview a candidate.
export async function GET(
  _request: Request,
  { params }: { params: Promise<{ orderId: string; candidateId: string }> },
) {
  try {
    if (process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW !== 'true') {
      return NextResponse.json({ error: 'feature_disabled' }, { status: 404 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId, candidateId } = await params
    if (!isUuid(orderId) || !isUuid(candidateId)) {
      return NextResponse.json({ error: 'invalid_request' }, { status: 400 })
    }
    const { data, error } = await auth.ctx.supabase
      .from('order_voucher_replacement_candidates')
      .select('storage_path, mime_type, original_filename')
      .eq('id', candidateId).eq('order_id', orderId).eq('account_id', auth.ctx.accountId).maybeSingle()
    if (error) return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    if (!data) return NextResponse.json({ error: 'not_found' }, { status: 404 })
    const { data: signed, error: storageError } = await supabaseAdmin().storage.from(ORDER_DOCS_BUCKET)
      .createSignedUrl(data.storage_path, SIGNED_URL_TTL_SECONDS)
    if (storageError || !signed?.signedUrl) return NextResponse.json({ error: 'storage_failed' }, { status: 502 })
    return NextResponse.json(
      { url: signed.signedUrl, mime_type: data.mime_type, filename: data.original_filename, expires_in: SIGNED_URL_TTL_SECONDS },
      { headers: { 'Cache-Control': 'no-store' } },
    )
  } catch (error) {
    return toErrorResponse(error)
  }
}
