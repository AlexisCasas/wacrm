import type { SupabaseClient } from '@supabase/supabase-js'

import { CONFIRMED_ITEM_COLUMNS, CONFIRMED_ORDER_COLUMNS, toOrder } from '@/lib/orders/confirmed-orders'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'
import { buildTemplateBodyParams } from '@/lib/orders/logistics/template-params'
import { manualCarrierTemplateHasShalomContent } from '@/lib/orders/manual-carrier-template-safety'
import { balanceErrorCode, formatSoles, readPaymentInstructions, resolveOrderBalance, type OrderBalance } from '@/lib/orders/payments/balance'
import { resolveTemplateRow } from '@/lib/whatsapp/template-body'
import { extractVariableIndices } from '@/lib/whatsapp/template-validators'

export interface ManualTemplatePrepared {
  name: string
  language: string
  params: string[]
  headerType: string | null
  orderId: string
  conversationId: string
}

/**
 * Prepares an account-configured packaging template for a MANUAL carrier only.
 * READ ONLY: no claim, no WhatsApp, no message creation, no payments modification,
 * no OCR, no Shalom guide. Does not modify any existing Shalom service.
 */
export async function prepareManualPackagingTemplate(
  admin: SupabaseClient, accountId: string, orderId: string,
): Promise<ServiceResult<ManualTemplatePrepared>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  const { data: mode, error: modeError } = await admin.from('order_tracking_modes')
    .select('tracking_mode').eq('account_id', accountId).eq('order_id', orderId).maybeSingle()
  if (modeError) return fail(503, 'tracking_mode_unavailable')
  if (mode?.tracking_mode !== 'manual') return fail(409, 'manual_mode_required')
  const { data: packing, error: packingError } = await admin.from('order_manual_carrier_packaging')
    .select('status, receipt_document_id').eq('account_id', accountId).eq('order_id', orderId).maybeSingle()
  if (packingError) return fail(503, 'manual_packaging_unavailable')
  if (!packing || packing.status !== 'packing' || !packing.receipt_document_id) return fail(409, 'manual_packaging_not_started')

  const { data: settings, error: settingsError } = await admin.from('order_logistics_settings')
    .select('packaging_template_name, packaging_template_language, packaging_template_params, packaging_balance_template_name, packaging_balance_template_language, packaging_balance_template_params')
    .eq('account_id', accountId).maybeSingle()
  if (settingsError) return fail(500, 'internal_error')
  const s = settings as {
    packaging_template_name: string | null; packaging_template_language: string | null; packaging_template_params: unknown[] | null
    packaging_balance_template_name: string | null; packaging_balance_template_language: string | null; packaging_balance_template_params: unknown[] | null
  } | null
  if (!s?.packaging_template_name || !s.packaging_template_language) return fail(409, 'template_not_configured')

  let config = {
    name: s.packaging_template_name, language: s.packaging_template_language,
    fields: s.packaging_template_params ?? [] as unknown[],
  }
  let balance: OrderBalance | null = null
  if (s.packaging_balance_template_name && s.packaging_balance_template_language) {
    balance = await resolveOrderBalance(admin, accountId, orderId)
    if (!balance.available) return fail(409, balanceErrorCode(balance.reason))
    if (balance.pending > 0) {
      config = {
        name: s.packaging_balance_template_name,
        language: s.packaging_balance_template_language,
        fields: s.packaging_balance_template_params ?? [],
      }
    }
  }

  const resolved = await resolveTemplateRow(admin, accountId, config.name, config.language)
  if (resolved.malformed) return fail(409, 'template_malformed')
  const template = resolved.row as { body_text: string; header_type?: string; header_content?: string; status?: string } | null
  if (!template) return fail(409, 'template_not_found')
  if (String(template.status ?? '').toUpperCase() !== 'APPROVED') return fail(409, 'template_not_approved')
  const headerType = template.header_type ?? null
  if (headerType === 'video' || (headerType === 'text' && extractVariableIndices(template.header_content ?? '').length > 0)) {
    return fail(409, 'template_header_unsupported')
  }
  // Manual agencies must not send Shalom-only variables OR fixed carrier
  // wording. Existing Shalom template selection and sender stay untouched.
  if (manualCarrierTemplateHasShalomContent({
    name: config.name, bodyText: template.body_text,
    headerText: template.header_content, fields: config.fields,
  })) return fail(409, 'shalom_specific_template')

  if (balance === null && config.fields.includes('pending_balance')) {
    balance = await resolveOrderBalance(admin, accountId, orderId)
    if (!balance.available) return fail(409, balanceErrorCode(balance.reason))
  }
  const paymentInstructions = config.fields.includes('payment_instructions') ? await readPaymentInstructions(admin, accountId) : null
  if (extractVariableIndices(template.body_text).length !== config.fields.length) return fail(409, 'template_params_mismatch')

  const { data: orderRow, error: orderError } = await admin.from('order_confirmations')
    .select(`${CONFIRMED_ORDER_COLUMNS}, dni`).eq('account_id', accountId).eq('id', orderId).maybeSingle()
  if (orderError) return fail(500, 'internal_error')
  if (!orderRow) return fail(404, 'not_found')
  const { data: lines, error: linesError } = await admin.from('order_confirmation_items')
    .select(CONFIRMED_ITEM_COLUMNS).eq('account_id', accountId).eq('order_id', orderId).order('line_number', { ascending: true })
  if (linesError) return fail(500, 'internal_error')
  const order = toOrder(orderRow as unknown as Parameters<typeof toOrder>[0], (lines ?? []) as unknown as Parameters<typeof toOrder>[1])
  if (!order.conversation_id) return fail(409, 'order_without_conversation')
  const params = buildTemplateBodyParams({
    customer_name: order.customer_name,
    product_summary: order.product_summary,
    quantity: order.quantity,
    total: order.total,
    destination: order.destination,
    seller_name: order.seller_name,
    dni: (orderRow as { dni: string | null }).dni,
    pending_balance: balance?.available ? formatSoles(balance.pending) : null,
    payment_instructions: paymentInstructions,
  }, config.fields)
  if (!params.ok) return fail(409, params.error)
  return { ok: true, status: 200, body: {
    name: config.name, language: resolved.language, params: params.params,
    headerType, orderId, conversationId: order.conversation_id,
  } }
}
