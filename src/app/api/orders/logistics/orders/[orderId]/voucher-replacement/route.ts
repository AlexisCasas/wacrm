import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { MAX_DOCUMENT_BYTES } from '@/lib/orders/logistics/constants'
import { isUuid } from '@/lib/orders/logistics/files'
import { authorize } from '@/lib/orders/logistics/http'
import { REPLACEMENT_CANDIDATE_COLUMNS, stageReplacementCandidate } from '@/lib/orders/logistics/voucher-replacement-staging'
import { assessVoucherReplacement, isVoucherReplacementReason, type VoucherReplacementPreflight } from '@/lib/orders/logistics/voucher-replacement-policy'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

const previewOn = () => process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW === 'true'
const stagingOn = () => previewOn() && process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_WRITE_ENABLED === 'true'
const activationOn = () => stagingOn() && process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_ACTIVATE_ENABLED === 'true'
const destinationOn = () => activationOn() && process.env.WACRM_SHALOM_VOUCHER_DESTINATION_CHANGE_ENABLED === 'true'
const disabled = () => NextResponse.json({ error: 'feature_disabled' }, { status: 404 })

// GET is a READ ONLY preflight; it is not proof of authority for a future
// change. This endpoint is not even called by the normal production UI.
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    if (!previewOn()) return disabled()
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })

    const db = supabaseAdmin()
    const accountId = auth.ctx.accountId
    const [order, logistics, mode, shipment, cancellations, finalizations, manualDeliveries, templateDispatches, customerDispatches, voucherDispatches, settings, candidates, profile] =
      await Promise.all([
        db.from('order_confirmations').select('id, destination').eq('id', orderId).eq('account_id', accountId).maybeSingle(),
        db.from('order_logistics').select('status, packaging_mode, voucher_document_id, version').eq('order_id', orderId).eq('account_id', accountId).maybeSingle(),
        db.from('order_tracking_modes').select('tracking_mode').eq('order_id', orderId).eq('account_id', accountId).maybeSingle(),
        db.from('order_shipments').select('tracking_state, logistic_status, identifier_version, tracking_number, tracking_code').eq('order_id', orderId).eq('account_id', accountId).maybeSingle(),
        db.from('order_cancellations').select('order_id').eq('order_id', orderId).eq('account_id', accountId).limit(1),
        db.from('order_finalizations').select('order_id').eq('order_id', orderId).eq('account_id', accountId).is('cleared_at', null).limit(1),
        db.from('order_manual_deliveries').select('order_id').eq('order_id', orderId).eq('account_id', accountId).limit(1),
        db.from('order_template_dispatches').select('id').eq('order_id', orderId).eq('account_id', accountId).in('status', ['claimed', 'sending', 'uncertain']).limit(1),
        db.from('order_customer_template_dispatches').select('id').eq('order_id', orderId).eq('account_id', accountId).in('status', ['claimed', 'sending', 'uncertain']).limit(1),
        db.from('order_shipment_voucher_messages').select('id').eq('order_id', orderId).eq('account_id', accountId).in('status', ['claimed', 'sending', 'uncertain']).limit(1),
        db.from('order_logistics_settings').select('shalom_voucher_replacement_enabled, shalom_voucher_destination_change_enabled').eq('account_id', accountId).maybeSingle(),
        db.from('order_voucher_replacement_candidates').select(REPLACEMENT_CANDIDATE_COLUMNS)
          .eq('order_id', orderId).eq('account_id', accountId).order('created_at', { ascending: false }).limit(5),
        db.from('profiles').select('operational_role').eq('account_id', accountId).eq('user_id', auth.ctx.userId).maybeSingle(),
      ])
    if ([order, logistics, mode, shipment, cancellations, finalizations, manualDeliveries, templateDispatches,
      customerDispatches, voucherDispatches, settings, candidates, profile].some((r) => r.error)) {
      console.error('[shalom-vr02] read-only preflight failed')
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    if (!order.data) return NextResponse.json({ error: 'not_found' }, { status: 404 })

    const l = logistics.data as { status: VoucherReplacementPreflight['logisticsStatus']; packaging_mode: VoucherReplacementPreflight['packagingMode']; voucher_document_id: string | null; version: number } | null
    const s = shipment.data as { tracking_state: string | null; logistic_status: string | null; identifier_version: number; tracking_number: string; tracking_code: string } | null
    const m = mode.data as { tracking_mode: string } | null
    const input: VoucherReplacementPreflight = {
      logisticsStatus: l?.status ?? null,
      packagingMode: l?.packaging_mode ?? null,
      currentVoucherId: l?.voucher_document_id ?? null,
      trackingMode: m?.tracking_mode ?? 'shalom',
      trackingState: s?.tracking_state ?? null,
      logisticStatus: s?.logistic_status ?? null,
      cancelled: (cancellations.data?.length ?? 0) > 0,
      finalized: (finalizations.data?.length ?? 0) > 0,
      manuallyDelivered: (manualDeliveries.data?.length ?? 0) > 0,
      hasUnresolvedDispatch: (templateDispatches.data?.length ?? 0) > 0 ||
        (customerDispatches.data?.length ?? 0) > 0 || (voucherDispatches.data?.length ?? 0) > 0,
    }
    const decision = assessVoucherReplacement(input)
    const pending = (candidates.data ?? []).some((c) => c.status === 'pending_review')
    const enabled = settings.data?.shalom_voucher_replacement_enabled === true
    const canManage = stagingOn() && enabled &&
      (!decision.requiresSupervisor || profile.data?.operational_role === 'supervisor')
    const canStage = decision.eligible && canManage && !pending
    const canReview = decision.eligible && canManage && pending
    const pendingCandidate = (candidates.data ?? []).find((item) => item.status === 'pending_review')
    const pendingReviewed = pendingCandidate?.reviewed_at != null
    const currentDestination = order.data.destination?.trim() ?? ''
    const proposedDestination = pendingCandidate?.reviewed_destination?.trim() ?? ''
    const destinationChangeRequired = pendingReviewed && proposedDestination !== currentDestination
    const supervisor = profile.data?.operational_role === 'supervisor'
    const destinationFlag = settings.data?.shalom_voucher_destination_change_enabled === true
    const destinationAllowed = destinationOn() && destinationFlag && supervisor &&
      pendingCandidate?.reason !== 'not_found' && pendingCandidate?.reason !== 'other' &&
      proposedDestination.length > 0 && proposedDestination.length <= 150

    const authorization = destinationChangeRequired && pendingCandidate
      ? await db.from('order_voucher_destination_authorizations').select('id')
          .eq('account_id', accountId).eq('order_id', orderId)
          .eq('candidate_id', pendingCandidate.id).eq('candidate_version', pendingCandidate.row_version)
          .eq('logistics_version', l?.version ?? -1)
          .eq('previous_destination', currentDestination)
          .eq('new_destination', proposedDestination)
          .is('shipment_version', null).limit(1)
      : null
    // For orders with tracking, the authorization version must match the guide.
    const authorizedForShipment = destinationChangeRequired && pendingCandidate && s
      ? await db.from('order_voucher_destination_authorizations').select('id')
          .eq('account_id', accountId).eq('order_id', orderId)
          .eq('candidate_id', pendingCandidate.id).eq('candidate_version', pendingCandidate.row_version)
          .eq('logistics_version', l?.version ?? -1)
          .eq('previous_destination', currentDestination)
          .eq('new_destination', proposedDestination)
          .eq('shipment_version', s.identifier_version).limit(1)
      : null
    if (authorization?.error || authorizedForShipment?.error) {
      return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    }
    const destinationAuthorized = Boolean(
      s ? authorizedForShipment?.data?.length : authorization?.data?.length,
    )
    const canAuthorizeDestination = decision.eligible && canReview && destinationChangeRequired &&
      destinationAllowed && !destinationAuthorized
    // SHALOM-VR-10: the identity the current voucher stands for, decided by the database (same rule as activation).
    const recipient = l?.voucher_document_id
      ? await db.rpc('order_vr_recipient_dni', { p_account: accountId, p_order: orderId, p_document: l.voucher_document_id })
      : null
    if (recipient?.error) return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    const currentDni = (recipient?.data as string | null | undefined) ?? null
    const proposedDni = pendingCandidate?.reviewed_dni ?? null
    const recipientChangeRequired = Boolean(pendingReviewed && currentDni && proposedDni && proposedDni !== currentDni)
    const recipientRows = recipientChangeRequired && pendingCandidate
      ? await db.from('order_voucher_recipient_authorizations').select('shipment_version')
          .eq('account_id', accountId).eq('order_id', orderId)
          .eq('candidate_id', pendingCandidate.id).eq('candidate_version', pendingCandidate.row_version)
          .eq('logistics_version', l?.version ?? -1)
          .eq('previous_dni', currentDni as string).eq('new_dni', proposedDni as string)
      : null
    if (recipientRows?.error) return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    const recipientAuthorized = Boolean(
      (recipientRows?.data ?? []).some((r) => r.shipment_version === (s?.identifier_version ?? null)),
    )
    const canAuthorizeRecipient = canReview && activationOn() && recipientChangeRequired && supervisor && !recipientAuthorized
    // On a processed order only a Supervisor may register or change the guide (the database enforces it too).
    const guideBlocked = Boolean(pendingReviewed && !supervisor && l?.status === 'ready_for_dispatch' &&
      (!s || s.tracking_number !== pendingCandidate?.reviewed_guide_number || s.tracking_code !== pendingCandidate?.reviewed_guide_code))
    const canActivate = canReview && activationOn() && pendingReviewed && !guideBlocked && Boolean(proposedDni) &&
      (!destinationChangeRequired || (destinationAllowed && destinationAuthorized)) &&
      (!recipientChangeRequired || (supervisor && recipientAuthorized))
    const approved = (candidates.data ?? []).find(
      (item) => item.status === 'approved' && item.id === l?.voucher_document_id,
    )
    const sent = approved
      ? await db.from('order_customer_template_dispatches').select('id')
          .eq('account_id', accountId).eq('order_id', orderId)
          .eq('voucher_document_id', approved.id).eq('kind', 'voucher').eq('status', 'sent').limit(1)
      : null
    if (sent?.error) return NextResponse.json({ error: 'internal_error' }, { status: 500 })
    const approvedNoticePending = approved ? (sent?.data?.length ?? 0) === 0 : false

    return NextResponse.json({
      ...decision,
      preview_only: true, replacement_write_enabled: false,
      staging_enabled: canStage, review_enabled: canReview,
      withdraw_enabled: stagingOn() && enabled && pending,
      activation_enabled: canActivate,
      guide_change_requires_supervisor: guideBlocked,
      destination_change_required: Boolean(destinationChangeRequired),
      destination_authorized: destinationAuthorized,
      destination_authorization_enabled: Boolean(canAuthorizeDestination),
      confirmed_destination: currentDestination,
      current_recipient_dni: currentDni,
      recipient_change_required: recipientChangeRequired,
      recipient_authorized: recipientAuthorized,
      recipient_authorization_enabled: Boolean(canAuthorizeRecipient),
      approved_notice_pending: approvedNoticePending,
      logistics_version: l?.version ?? null,
      shipment_version: s?.identifier_version ?? null,
      candidates: candidates.data ?? [],
    }, { headers: { 'Cache-Control': 'no-store' } })
  } catch (error) {
    return toErrorResponse(error)
  }
}

// POST stages a correction file ONLY. No document is validated, no current
// voucher replaced, no tracking reset and no Meta notification is initiated.
export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    if (!stagingOn()) return disabled()
    if (request.headers.get('sec-fetch-site') === 'cross-site') {
      return NextResponse.json({ error: 'forbidden' }, { status: 403 })
    }
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    if (!isUuid(orderId)) return NextResponse.json({ error: 'invalid_order_id' }, { status: 400 })
    const limit = checkRateLimit('voucher-replacement:' + auth.ctx.userId, { limit: 12, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const declared = Number(request.headers.get('content-length') ?? 0)
    if (Number.isFinite(declared) && declared > MAX_DOCUMENT_BYTES + 64 * 1024) {
      return NextResponse.json({ error: 'file_too_large' }, { status: 413 })
    }
    let form: FormData
    try {
      form = await request.formData()
    } catch {
      return NextResponse.json({ error: 'invalid_form' }, { status: 400 })
    }
    const file = form.get('file')
    const reason = form.get('reason')
    const requestKey = form.get('request_key')
    if (!(file instanceof File)) return NextResponse.json({ error: 'file_required' }, { status: 400 })
    if (file.size > MAX_DOCUMENT_BYTES) return NextResponse.json({ error: 'file_too_large' }, { status: 413 })
    if (!isVoucherReplacementReason(reason)) return NextResponse.json({ error: 'invalid_reason' }, { status: 400 })
    const result = await stageReplacementCandidate(auth.ctx, supabaseAdmin(), {
      orderId, reason, requestKey: typeof requestKey === 'string' ? requestKey : '',
      fileName: file.name, bytes: new Uint8Array(await file.arrayBuffer()),
    })
    return result.ok
      ? NextResponse.json(result.body, { status: result.status, headers: { 'Cache-Control': 'no-store' } })
      : NextResponse.json({ error: result.error }, { status: result.status })
  } catch (error) {
    return toErrorResponse(error)
  }
}
