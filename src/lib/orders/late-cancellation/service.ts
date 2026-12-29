// Server side of the late-cancellation requests screen (Fase 3 · F3-UI-01).
//
//   READS use the CALLER's Supabase client: row-level security decides what exists (account isolation, logistics / supervisor only).
//   The ONLY write is request_late_cancellation (F3-03A), called with the service role because only service_role may execute it. The account and the
//   actor always come from the session; the database re-validates both and decides eligibility again after taking its locks.
//   Nothing here cancels, approves, refunds, stops tracking, touches payments, documents or logistics, or messages a customer.
import type { SupabaseClient } from '@supabase/supabase-js'
import { NextResponse } from 'next/server'

import { getCurrentAccount, type AccountContext } from '@/lib/auth/account'
import { decodeCursor, encodeCursor, idPrefixRange, parseLimit, resolveConfirmedOrdersAccess, sanitizeSearch } from '@/lib/orders/confirmed-orders'
import { resolveIncidentAccess, type OperationalArea } from '@/lib/orders/incidents/inbox'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

import {
  MAX_LATE_REASON,
  MIN_ORDER_SEARCH,
  previewEligibility,
  type LateRequestCreated,
  type LateRequestFacts,
  type LateRequestItem,
  type LateRequestList,
  type LateSituation,
  type OrderCandidate,
  type OrderCandidateList,
} from './types'
import { visibleOrdersFilter } from '@/lib/orders/visible-orders'

export type LateCancellationAccess = { kind: 'disabled' } | { kind: 'forbidden' } | { kind: 'ok'; area: OperationalArea; visibleFrom: string | null }

const CANDIDATE_LIMIT = 10

/**
 * Feature gate and role, fail-closed: everything the incidents inbox needs (logistics_mvp_enabled, logistics / supervisor area, agent+, incidents
 * switch) AND the account's own late_cancellation_settings.requests_enabled (default off; also "off" when the lookup fails). Commercial has no
 * access until D05 is decided.
 */
export async function resolveLateCancellationAccess(ctx: AccountContext): Promise<LateCancellationAccess> {
  const incidents = await resolveIncidentAccess(ctx)
  if (incidents.kind !== 'ok') return { kind: incidents.kind }
  const { data, error } = await ctx.supabase.from('late_cancellation_settings').select('requests_enabled').eq('account_id', ctx.accountId).maybeSingle()
  if (error) {
    console.error('[late-cancellation] settings lookup failed:', error.code)
    return { kind: 'disabled' }
  }
  if ((data as { requests_enabled?: boolean } | null)?.requests_enabled !== true) return { kind: 'disabled' }
  const orders = await resolveConfirmedOrdersAccess(ctx)
  if (orders.kind !== 'ok') return { kind: orders.kind }
  return { kind: 'ok', area: incidents.area, visibleFrom: orders.visibleFrom }
}

export async function authorizeLateCancellations(): Promise<
  { ok: true; ctx: AccountContext; area: OperationalArea; visibleFrom: string | null } | { ok: false; response: NextResponse }
> {
  const ctx = await getCurrentAccount()
  const access = await resolveLateCancellationAccess(ctx)
  if (access.kind === 'disabled') return { ok: false, response: NextResponse.json({ error: 'feature_disabled' }, { status: 403 }) }
  if (access.kind === 'forbidden') return { ok: false, response: NextResponse.json({ error: 'operational_role_required' }, { status: 403 }) }
  return { ok: true, ctx, area: access.area, visibleFrom: access.visibleFrom }
}

const internal = (what: string, code: string | undefined) => {
  console.error(`[late-cancellation] ${what} failed:`, code)
  return fail(500, 'internal_error')
}

const str = (v: unknown): string | null => (typeof v === 'string' ? v : null)

/** Only these keys of the stored facts leave the server: states and yes/no, never amounts, payments or personal data. */
export function pickFacts(raw: unknown): LateRequestFacts {
  const f = (typeof raw === 'object' && raw !== null ? raw : {}) as Record<string, unknown>
  return {
    logistics_status: str(f.logistics_status),
    has_voucher: f.has_voucher === true,
    shipment_status: str(f.shipment_status),
    tracking_state: str(f.tracking_state),
    pickup_state: str(f.pickup_state),
  }
}

// ------------------------------------------------------------------------------------------------------------------------------------------
// List
// ------------------------------------------------------------------------------------------------------------------------------------------

const REQUEST_COLUMNS = 'id, order_id, incident_id, reason, situation, facts, requested_by_name, requested_by_role, created_at'

type RequestRow = {
  id: string
  order_id: string
  incident_id: string
  reason: string
  situation: LateSituation
  facts: unknown
  requested_by_name: string
  requested_by_role: string
  created_at: string
}

async function incidentStates(ctx: AccountContext, ids: string[]): Promise<Map<string, { status: LateRequestItem['incident_status']; assignee: string | null }>> {
  if (ids.length === 0) return new Map()
  const { data } = await ctx.supabase.from('logistics_incidents').select('id, status, assignee_name').eq('account_id', ctx.accountId).in('id', ids)
  return new Map(
    ((data ?? []) as Array<{ id: string; status: LateRequestItem['incident_status']; assignee_name: string | null }>).map((i) => [i.id, { status: i.status, assignee: i.assignee_name }]),
  )
}

async function customerNames(ctx: AccountContext, orderIds: string[]): Promise<Map<string, string>> {
  if (orderIds.length === 0) return new Map()
  const { data } = await ctx.supabase.from('order_confirmations').select('id, customer_name').eq('account_id', ctx.accountId).in('id', orderIds)
  return new Map(((data ?? []) as Array<{ id: string; customer_name: string }>).map((o) => [o.id, o.customer_name]))
}

export async function listLateRequests(ctx: AccountContext, area: OperationalArea, params: URLSearchParams): Promise<ServiceResult<LateRequestList>> {
  const limit = parseLimit(params.get('limit'))
  if (limit === null) return fail(400, 'invalid_limit')

  // Search is by ORDER reference only: a full id or a prefix of at least 8 hex characters. The text never reaches the filter.
  const q = (params.get('q') ?? '').trim()
  const range = q ? idPrefixRange(q) : null
  if (q && !range) return fail(400, 'invalid_search')

  const rawCursor = params.get('cursor')
  const cursor = rawCursor ? decodeCursor(rawCursor) : null
  if (rawCursor && !cursor) return fail(400, 'invalid_cursor')

  let query = ctx.supabase.from('late_cancellation_requests').select(REQUEST_COLUMNS).eq('account_id', ctx.accountId)
  if (range) query = query.gte('order_id', range.lo).lte('order_id', range.hi)
  if (cursor) query = query.or(`created_at.lt.${cursor.t},and(created_at.eq.${cursor.t},id.lt.${cursor.id})`)
  const { data, error } = await query.order('created_at', { ascending: false }).order('id', { ascending: false }).limit(limit + 1)
  if (error) return internal('list', error.code)

  const rows = (data ?? []) as unknown as RequestRow[]
  const page = rows.slice(0, limit)
  const [incidents, names] = await Promise.all([incidentStates(ctx, [...new Set(page.map((r) => r.incident_id))]), customerNames(ctx, [...new Set(page.map((r) => r.order_id))])])
  const last = page[page.length - 1]
  return {
    ok: true,
    status: 200,
    body: {
      requests: page.map((r) => ({
        id: r.id,
        order_id: r.order_id,
        customer_name: names.get(r.order_id) ?? null,
        incident_id: r.incident_id,
        incident_status: incidents.get(r.incident_id)?.status ?? null,
        incident_assignee: incidents.get(r.incident_id)?.assignee ?? null,
        situation: r.situation,
        reason: r.reason,
        requested_by_name: r.requested_by_name,
        requested_by_role: r.requested_by_role,
        created_at: r.created_at,
        facts: pickFacts(r.facts),
      })),
      next_cursor: rows.length > limit && last ? encodeCursor({ t: last.created_at, id: last.id }) : null,
      me: ctx.userId,
      area,
    },
  }
}

// ------------------------------------------------------------------------------------------------------------------------------------------
// Order search (READ ONLY): the orders of THIS account the caller may read, with the state facts the screen shows
// ------------------------------------------------------------------------------------------------------------------------------------------

export async function searchOrders(ctx: AccountContext, admin: SupabaseClient, visibleFrom: string | null, params: URLSearchParams): Promise<ServiceResult<OrderCandidateList>> {
  const q = sanitizeSearch(params.get('q'))
  if (q.length < MIN_ORDER_SEARCH) return fail(400, 'invalid_search')

  let query = ctx.supabase.from('order_confirmations').select('id, customer_name, product, destination').eq('account_id', ctx.accountId)
  query = (await visibleOrdersFilter(ctx.accountId, visibleFrom))(query)
  const range = idPrefixRange(q)
  query = query.or(`customer_name.ilike.*${q}*${range ? `,and(id.gte.${range.lo},id.lte.${range.hi})` : ''}`)
  const { data, error } = await query.order('confirmed_at', { ascending: false }).order('id', { ascending: false }).limit(CANDIDATE_LIMIT)
  if (error) return internal('order search', error.code)

  const orders = (data ?? []) as Array<{ id: string; customer_name: string; product: string; destination: string }>
  if (orders.length === 0) return { ok: true, status: 200, body: { orders: [] } }
  const ids = orders.map((o) => o.id)
  const base = (table: string, columns: string) => ctx.supabase.from(table).select(columns).eq('account_id', ctx.accountId).in('order_id', ids)

  const [cancelled, shipments, manual, finalized, logistics, vouchers, requests] = await Promise.all([
    base('order_cancellations', 'order_id'),
    base('order_shipments', 'order_id, logistic_status, tracking_state, pickup_state'),
    base('order_manual_deliveries', 'order_id'),
    // order_finalizations is service-role only (no grant to signed-in users). Only a yes/no for ids the CALLER's own client just returned, scoped by account.
    admin.from('order_finalizations').select('order_id').eq('account_id', ctx.accountId).in('order_id', ids).is('cleared_at', null),
    base('order_logistics', 'order_id, status'),
    base('order_documents', 'order_id').eq('kind', 'voucher').in('status', ['pending_review', 'validated']),
    base('late_cancellation_requests', 'id, order_id, incident_id'),
  ])
  for (const [name, r] of [['cancellations', cancelled], ['shipments', shipments], ['manual deliveries', manual], ['finalizations', finalized], ['logistics', logistics], ['vouchers', vouchers], ['requests', requests]] as const) {
    if (r.error) return internal(`order ${name}`, r.error.code)
  }

  const idSet = (r: { data: unknown }) => new Set(((r.data ?? []) as unknown as Array<{ order_id: string }>).map((x) => x.order_id))
  const cancelledIds = idSet(cancelled)
  const manualIds = idSet(manual)
  const finalizedIds = idSet(finalized)
  const voucherIds = idSet(vouchers)
  const shipmentBy = new Map(((shipments.data ?? []) as unknown as Array<{ order_id: string; logistic_status: string | null; tracking_state: string | null; pickup_state: string | null }>).map((s) => [s.order_id, s]))
  const logisticsBy = new Map(((logistics.data ?? []) as unknown as Array<{ order_id: string; status: string }>).map((l) => [l.order_id, l.status]))
  const requestRows = (requests.data ?? []) as unknown as Array<{ id: string; order_id: string; incident_id: string }>
  const states = await incidentStates(ctx, [...new Set(requestRows.map((r) => r.incident_id))])
  // an OPEN request is one whose incident is not resolved
  const openBy = new Map(requestRows.filter((r) => states.get(r.incident_id)?.status !== 'resolved').map((r) => [r.order_id, { request_id: r.id, incident_id: r.incident_id }]))

  const out: OrderCandidate[] = orders.map((o) => {
    const s = shipmentBy.get(o.id)
    const facts = {
      cancelled: cancelledIds.has(o.id),
      closed: s?.logistic_status === 'delivered' || s?.tracking_state === 'delivered' || manualIds.has(o.id) || finalizedIds.has(o.id),
      has_shipment: s !== undefined,
      shipment_status: s?.logistic_status ?? null,
      logistics_status: logisticsBy.get(o.id) ?? null,
      has_voucher: voucherIds.has(o.id),
    }
    const open = openBy.get(o.id) ?? null
    const preview = previewEligibility(facts)
    return {
      id: o.id,
      customer_name: o.customer_name,
      product: o.product,
      destination: o.destination,
      logistics_status: facts.logistics_status,
      shipment_status: s ? (s.logistic_status ?? 'registered') : null,
      tracking_state: s?.tracking_state ?? null,
      pickup_state: s?.pickup_state ?? null,
      has_voucher: facts.has_voucher,
      // an order that already has an open request is reported as such, unless it can no longer take one at all
      eligibility: open && preview.eligible ? { eligible: false, reason: 'already_open' } : preview,
      open_request: open,
    }
  })
  return { ok: true, status: 200, body: { orders: out } }
}

// ------------------------------------------------------------------------------------------------------------------------------------------
// Create (the only write)
// ------------------------------------------------------------------------------------------------------------------------------------------

const REQUEST_KEY = /^[A-Za-z0-9._-]{8,80}$/

const RAISED: Record<string, number> = { invalid_request: 400, request_key_conflict: 409 }

/** Refusals the database answers as {"ok": false, "reason": ...}: nothing was written. */
const REFUSED: Record<string, number> = { order_cancelled: 409, order_closed: 409, use_existing_cancellation: 409 }

export async function createLateRequest(
  ctx: AccountContext,
  admin: SupabaseClient,
  visibleFrom: string | null,
  body: Record<string, unknown>,
): Promise<ServiceResult<LateRequestCreated>> {
  if (typeof body.order_id !== 'string' || !isUuid(body.order_id)) return fail(400, 'invalid_order')
  if (typeof body.request_key !== 'string' || !REQUEST_KEY.test(body.request_key)) return fail(400, 'invalid_request_key')
  const reason = typeof body.reason === 'string' ? body.reason.trim() : ''
  if (!reason) return fail(400, 'reason_required')
  if (reason.length > MAX_LATE_REASON) return fail(400, 'reason_too_long')

  // The order must be visible to the caller BEFORE the privileged call: unknown, foreign and out-of-cutoff ids are the same answer.
  let lookup = ctx.supabase.from('order_confirmations').select('id').eq('account_id', ctx.accountId).eq('id', body.order_id)
  lookup = (await visibleOrdersFilter(ctx.accountId, visibleFrom))(lookup)
  const found = await lookup.maybeSingle()
  if (found.error) return internal('order lookup', found.error.code)
  if (!found.data) return fail(404, 'not_found')

  const { data, error } = await admin.rpc('request_late_cancellation', {
    p_account: ctx.accountId,
    p_actor: ctx.userId,
    p_request_key: `ui:${body.request_key}`,
    p_order: body.order_id,
    p_reason: reason,
  })
  if (error) {
    if (error.code === '42501') return error.message === 'feature_disabled' ? fail(403, 'feature_disabled') : fail(403, 'forbidden')
    if (error.code === '22023' && RAISED[error.message]) return fail(RAISED[error.message], error.message)
    return internal('request_late_cancellation', error.code)
  }
  const result = data as {
    ok: boolean
    reason?: string
    created?: boolean
    replayed?: boolean
    request_id?: string
    incident_id?: string
    situation?: LateSituation
  }
  if (!result.ok) {
    if (result.reason === 'disabled') return fail(403, 'feature_disabled')
    return fail(REFUSED[result.reason ?? ''] ?? 409, result.reason ?? 'refused')
  }
  const alreadyOpen = result.reason === 'already_open'
  return {
    ok: true,
    // 201 only when this call wrote the record; a repeat of the same request or an already open one wrote nothing
    status: result.created === true ? 201 : 200,
    body: {
      ok: true,
      created: result.created === true,
      replayed: result.replayed === true,
      already_open: alreadyOpen,
      request_id: result.request_id as string,
      incident_id: result.incident_id as string,
      situation: result.situation as LateSituation,
    },
  }
}
