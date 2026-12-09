import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { MAX_DOCUMENT_BYTES, OCR_TIMEOUT_MS, ORDER_DOCS_BUCKET } from '@/lib/orders/logistics/constants'
import { isAllowedMime, isUuid, sniffMime } from '@/lib/orders/logistics/files'
import { authorize } from '@/lib/orders/logistics/http'
import { normalizeOcrOutput } from '@/lib/orders/logistics/ocr/normalize-result'
import { resolveOcrProvider } from '@/lib/orders/logistics/ocr/providers'
import { VoucherOcrError } from '@/lib/orders/logistics/ocr/types'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// Optional, read-only extraction of a pending V2/V3 candidate.
// No candidate/order/payment write, no activation, no Meta send, no persisted OCR output.
// Uses the SAME OCR provider configured for ordinary Shalom vouchers.
export async function POST(
  request: Request,
  { params }: { params: Promise<{ orderId: string; candidateId: string }> },
) {
  try {
    if (process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW !== 'true' ||
        process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_WRITE_ENABLED !== 'true') {
      return NextResponse.json({ error: 'feature_disabled' }, { status: 404 })
    }
    if (request.headers.get('sec-fetch-site') === 'cross-site') {
      return NextResponse.json({ error: 'forbidden' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId, candidateId } = await params
    if (!isUuid(orderId) || !isUuid(candidateId)) {
      return NextResponse.json({ error: 'invalid_id' }, { status: 400 })
    }
    const limit = checkRateLimit(
      'voucher-replacement-ocr:' + auth.ctx.accountId + ':' + auth.ctx.userId,
      { limit: 10, windowMs: 60_000 },
    )
    if (!limit.success) return rateLimitResponse(limit) as NextResponse

    const provider = resolveOcrProvider()
    if (provider.name === 'not_configured') {
      return NextResponse.json({ error: 'ocr_not_configured' }, { status: 503 })
    }
    const admin = supabaseAdmin()
    const [setting, candidate] = await Promise.all([
      admin.from('order_logistics_settings')
        .select('shalom_voucher_replacement_enabled')
        .eq('account_id', auth.ctx.accountId).maybeSingle(),
      admin.from('order_voucher_replacement_candidates')
        .select('storage_path, status')
        .eq('id', candidateId).eq('order_id', orderId)
        .eq('account_id', auth.ctx.accountId).maybeSingle(),
    ])
    if (setting.error || candidate.error) {
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    if (setting.data?.shalom_voucher_replacement_enabled !== true) {
      return NextResponse.json({ error: 'feature_disabled' }, { status: 403 })
    }
    if (!candidate.data) return NextResponse.json({ error: 'not_found' }, { status: 404 })
    if (candidate.data.status !== 'pending_review') {
      return NextResponse.json({ error: 'candidate_closed' }, { status: 409 })
    }
    const { data: file, error: storageError } = await admin.storage.from(ORDER_DOCS_BUCKET)
      .download(candidate.data.storage_path)
    if (storageError || !file) {
      return NextResponse.json({ error: 'ocr_file_unavailable' }, { status: 502 })
    }
    const bytes = new Uint8Array(await file.arrayBuffer())
    if (!bytes.length || bytes.length > MAX_DOCUMENT_BYTES) {
      return NextResponse.json({ error: 'ocr_unreadable' }, { status: 422 })
    }
    const mimeType = sniffMime(bytes)
    if (!isAllowedMime(mimeType)) {
      return NextResponse.json({ error: 'ocr_unreadable' }, { status: 422 })
    }

    const controller = new AbortController()
    let timer: ReturnType<typeof setTimeout> | undefined
    try {
      const timeout = new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => {
          controller.abort()
          reject(new VoucherOcrError('ocr_timeout'))
        }, OCR_TIMEOUT_MS)
      })
      const work = provider.extract({ bytes, mimeType, signal: controller.signal })
      work.catch(() => undefined)
      const output = await Promise.race([work, timeout])
      const fields = normalizeOcrOutput(output).fields
      const safe = (key: string, pattern: RegExp): string => {
        const field = fields[key]
        const value = field?.value?.trim() ?? ''
        return field && field.confidence >= 0.75 && pattern.test(value) ? value : ''
      }
      const suggestion = {
        number: safe('shalom_number', /^[0-9]{6,12}$/),
        code: safe('shalom_code', /^[A-Za-z0-9]{3,6}$/).toUpperCase(),
        destination: safe('destination', /^.{1,150}$/),
        dni: safe('dni', /^[0-9]{8,12}$/),
      }
      return NextResponse.json({ fields: suggestion }, { headers: { 'Cache-Control': 'no-store' } })
    } catch (error) {
      const code = error instanceof VoucherOcrError ? error.code : 'ocr_provider_error'
      return NextResponse.json({ error: code }, { status: code === 'ocr_timeout' ? 504 : 502 })
    } finally {
      if (timer) clearTimeout(timer)
    }
  } catch (error) {
    return toErrorResponse(error)
  }
}
