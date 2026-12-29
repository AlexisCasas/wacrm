// Server side of the recovery-candidates inbox (Fase 3 · F3-UI-02).
//
//   READS use the CALLER's Supabase client: row-level security decides what exists (recovery_candidates_select = the people who read incidents).
//   The service role is used for TWO things only: dismiss_recovery_candidate (the only write) and recovery_candidate_blockers (a read-only function
//   that only service_role may execute). The account and the actor always come from the session; the database re-validates both.
//   Nothing here identifies, reserves, resells, refunds, cancels, confirms a payment, changes a shipment or messages a customer.
import type { SupabaseClient } from '@supabase/supabase-js'
import { NextResponse } from 'next/server'

import { getCurrentAccount, type AccountContext } from '@/lib/auth/account'
import { decodeCursor, encodeCursor, idPrefixRange, parseLimit, resolveConfirmedOrdersAccess, sanitizeSearch } from '@/lib/orders/confirmed-orders'
import { resolveIncidentAccess, type OperationalArea } from '@/lib/orders/incidents/inbox'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

import {
  CANDIDATE_BLOCKERS,
  CANDIDATE_REASONS,
  CANDIDATE_STATUSES,
  MAX_DISMISS_REASON,
  type CandidateBlocker,
  type CandidateDetail,
  type CandidateEvidence,
  type CandidateHistoryEntry,
  type CandidateList,
  type CandidateStatus,
  type CandidateListItem,
  type CandidatePermissions,
  type DismissResult,
} from './types'
import { visibleOrdersFilter } from '@/lib/orders/visible-orders'

export type RecoveryAccess = { kind: 'disabled' } | { kind: 'forbidden' } | { kind: 'ok'; area: OperationalArea; visibleFrom: string | null }

/**
 * Setting a candidate aside ("not relevant") needs TWO locks. (1) The AREA: product owner decision of 2026-12-04 allows exactly the areas the database
 * already lets act on incidents (logistics and supervisor; commercial never). Dismissing says nothing about the order, so this is NOT the D05 decision
 * (who authorises cancellations or resales), which stays pending and is not implemented. (2) The deployment variable below, read at runtime (not frozen
 * at build time), which is OFF unless set to exactly 'true': a deploy keeps dismissal dark until someone turns it on. Neither lock grants anything alone.
 * Session, account, same origin, the account's switches and the database function (which checks the actor again) stay mandatory. Reading is unaffected.
 */
export const DISMISS_AUTHORIZED_AREAS: readonly OperationalArea[] = ['logistics', 'supervisor']
const DISMISS_VARIABLE = 'RECOVERY_CANDIDATES_DISMISS_ENABLED'
export const dismissAuthorized = (area: OperationalArea, env: Record<string, string | undefined> = process.env): boolean =>
  env[DISMISS_VARIABLE]?.trim() === 'true' && DISMISS_AUTHORIZED_AREAS.includes(area)

/**
 * Fail-closed gate: everything the incidents inbox needs (logistics module, logistics / supervisor area, agent+, incidents switch) AND the account's own
 * recovery_candidate_settings.identification_enabled (default off; also "off" when the lookup fails). Commercial has no access.
 */
export async function resolveRecoveryAccess(ctx: AccountContext): Promise<RecoveryAccess> {
  const incidents = await resolveIncidentAccess(ctx)
  if (incidents.kind !== 'ok') return { kind: incidents.kind }
  const { data, error } = await ctx.supabase.from('recovery_candidate_settings').select('identification_enabled').eq('account_id', ctx.accountId).maybeSingle()
  if (error) {
    console.error('[recovery-candidates] settings lookup failed:', error.code)
    return { kind: 'disabled' }
  }
  if ((data as { identification_enabled?: boolean } | null)?.identification_enabled !== true) return { kind: 'disabled' }
  const orders = await resolveConfirmedOrdersAccess(ctx)
  if (orders.kind !== 'ok') return { kind: orders.kind }
  return { kind: 'ok', area: incidents.area, visibleFrom: orders.visibleFrom }
}

export async function authorizeRecovery(): Promise<
  { ok: true; ctx: AccountContext; area: OperationalArea; visibleFrom: string | null } | { ok: false; response: NextResponse }
> {
  const ctx = await getCurrentAccount()
  const access = await resolveRecoveryAccess(ctx)
  if (access.kind === 'disabled') return { ok: false, response: NextResponse.json({ error: 'feature_disabled' }, { status: 403 }) }
  if (access.kind === 'forbidden') return { ok: false, response: NextResponse.json({ error: 'operational_role_required' }, { status: 403 }) }
  return { ok: true, ctx, area: access.area, visibleFrom: access.visibleFrom }
}

const internal = (what: string, code: string | undefined) => {
  console.error(`[recovery-candidates] ${what} failed:`, code)
  return fail(500, 'internal_error')
}

const oneOf = <T extends string>(list: readonly T[], value: string): value is T => (list as readonly string[]).includes(value)
const str = (v: unknown): string | null => (typeof v === 'string' ? v : null)

const LIST_COLUMNS = 'id, order_id, reason, location, status, blockers, identified_at, identified_by_name, identified_by_role, closed_at, closed_reason'
const NAME_MATCH_LIMIT = 100

type CandidateRow = Omit<CandidateListItem, 'customer_name'>

async function customerNames(ctx: AccountContext, orderIds: string[]): Promise<Map<string, string>> {
  if (orderIds.length === 0) return new Map()
  const { data } = await ctx.supabase.from('order_confirmations').select('id, customer_name').eq('account_id', ctx.accountId).in('id', orderIds)
  return new Map(((data ?? []) as Array<{ id: string; customer_name: string }>).map((o) => [o.id, o.customer_name]))
}

/** Only the stored blockers the contract defines leave the server. */
const blockersOf = (raw: unknown): CandidateBlocker[] => (Array.isArray(raw) ? raw.filter((b): b is CandidateBlocker => typeof b === 'string' && oneOf(CANDIDATE_BLOCKERS, b)) : [])

// ------------------------------------------------------------------------------------------------------------------------------------------
// List
// ------------------------------------------------------------------------------------------------------------------------------------------

export async function listCandidates(ctx: AccountContext, visibleFrom: string | null, params: URLSearchParams): Promise<ServiceResult<CandidateList>> {
  const limit = parseLimit(params.get('limit'))
  if (limit === null) return fail(400, 'invalid_limit')
  const status = params.get('status') ?? ''
  if (status && !oneOf(CANDIDATE_STATUSES, status)) return fail(400, 'invalid_status')
  const reason = params.get('reason') ?? ''
  if (reason && !oneOf(CANDIDATE_REASONS, reason)) return fail(400, 'invalid_reason')
  const rawCursor = params.get('cursor')
  const cursor = rawCursor ? decodeCursor(rawCursor) : null
  if (rawCursor && !cursor) return fail(400, 'invalid_cursor')

  // Search by order reference (id or prefix, 8+ hex) or by customer name. The text is cleaned of every character with a meaning in a filter.
  const q = sanitizeSearch(params.get('q'))
  if ((params.get('q') ?? '').trim() && q.length < 2) return fail(400, 'invalid_search')
  let orderIds: string[] | null = null
  if (q) {
    const range = idPrefixRange(q)
    let names = ctx.supabase.from('order_confirmations').select('id').eq('account_id', ctx.accountId)
    names = (await visibleOrdersFilter(ctx.accountId, visibleFrom))(names)
    const found = await names.or(`customer_name.ilike.*${q}*${range ? `,and(id.gte.${range.lo},id.lte.${range.hi})` : ''}`).limit(NAME_MATCH_LIMIT)
    if (found.error) return internal('order search', found.error.code)
    orderIds = ((found.data ?? []) as Array<{ id: string }>).map((o) => o.id)
    if (orderIds.length === 0) return { ok: true, status: 200, body: { candidates: [], next_cursor: null, me: ctx.userId } }
  }

  let query = ctx.supabase.from('recovery_candidates').select(LIST_COLUMNS).eq('account_id', ctx.accountId)
  if (status) query = query.eq('status', status)
  if (reason) query = query.eq('reason', reason)
  if (orderIds) query = query.in('order_id', orderIds)
  if (cursor) query = query.or(`identified_at.lt.${cursor.t},and(identified_at.eq.${cursor.t},id.lt.${cursor.id})`)
  const { data, error } = await query.order('identified_at', { ascending: false }).order('id', { ascending: false }).limit(limit + 1)
  if (error) return internal('list', error.code)

  const rows = (data ?? []) as unknown as CandidateRow[]
  const page = rows.slice(0, limit)
  const names = await customerNames(ctx, [...new Set(page.map((r) => r.order_id))])
  const last = page[page.length - 1]
  return {
    ok: true,
    status: 200,
    body: {
      // explicit, never a spread of the row: only these fields can leave
      candidates: page.map((r) => ({
        id: r.id,
        order_id: r.order_id,
        customer_name: names.get(r.order_id) ?? null,
        reason: r.reason,
        location: r.location,
        status: r.status,
        blockers: blockersOf(r.blockers),
        identified_at: r.identified_at,
        identified_by_name: r.identified_by_name,
        identified_by_role: r.identified_by_role,
        closed_at: r.closed_at,
        closed_reason: r.closed_reason,
      })),
      next_cursor: rows.length > limit && last ? encodeCursor({ t: last.identified_at, id: last.id }) : null,
      me: ctx.userId,
    },
  }
}

// ------------------------------------------------------------------------------------------------------------------------------------------
// Detail
// ------------------------------------------------------------------------------------------------------------------------------------------

export const permissionsFor = (status: CandidateStatus, area: OperationalArea, env?: Record<string, string | undefined>): CandidatePermissions => {
  if (status !== 'identified') return { dismiss: false, dismiss_blocked: 'not_identified' }
  return dismissAuthorized(area, env) ? { dismiss: true, dismiss_blocked: null } : { dismiss: false, dismiss_blocked: 'not_authorized' }
}

/** Only these keys of the stored evidence leave the server: categories and dates, never the financial flags it also holds. */
export function pickEvidence(raw: unknown): CandidateEvidence {
  const e = (typeof raw === 'object' && raw !== null ? raw : {}) as Record<string, unknown>
  return {
    tracking_state: str(e.tracking_state),
    pickup_state: str(e.pickup_state),
    shipment_status: str(e.shipment_status),
    arrival_date: str(e.arrival_date),
    date_basis: str(e.date_basis),
    entered_source: str(e.entered_source),
    due_date: str(e.due_date),
    days_since_arrival: typeof e.days_since_arrival === 'number' ? e.days_since_arrival : null,
    request_situation: str(e.request_situation),
    request_created_at: str(e.request_created_at),
  }
}

export async function getCandidateDetail(ctx: AccountContext, admin: SupabaseClient, area: OperationalArea, id: string): Promise<ServiceResult<CandidateDetail>> {
  if (!isUuid(id)) return fail(404, 'not_found')
  const found = await ctx.supabase
    .from('recovery_candidates')
    .select(`${LIST_COLUMNS}, guide_masked, destination_episode, rules_version, evidence, late_cancellation_request_id, closed_by`)
    .eq('account_id', ctx.accountId)
    .eq('id', id)
    .maybeSingle()
  if (found.error) return internal('detail', found.error.code)
  if (!found.data) return fail(404, 'not_found')
  const row = found.data as unknown as CandidateRow & {
    guide_masked: string
    destination_episode: number
    rules_version: number
    evidence: unknown
    late_cancellation_request_id: string | null
    closed_by: string | null
  }

  const own = (table: string, columns: string) => ctx.supabase.from(table).select(columns).eq('account_id', ctx.accountId).eq('order_id', row.order_id)
  const [order, shipment, logistics, vouchers, request, closer] = await Promise.all([
    ctx.supabase.from('order_confirmations').select('id, customer_name, product, destination').eq('account_id', ctx.accountId).eq('id', row.order_id).maybeSingle(),
    own('order_shipments', 'logistic_status, tracking_state, pickup_state').maybeSingle(),
    own('order_logistics', 'status').maybeSingle(),
    own('order_documents', 'id').eq('kind', 'voucher').in('status', ['pending_review', 'validated']).limit(1),
    row.late_cancellation_request_id
      ? ctx.supabase
          .from('late_cancellation_requests')
          .select('id, incident_id, situation, reason, requested_by_name, created_at')
          .eq('account_id', ctx.accountId)
          .eq('id', row.late_cancellation_request_id)
          .maybeSingle()
      : Promise.resolve({ data: null, error: null }),
    row.closed_by && row.status === 'dismissed'
      ? ctx.supabase.from('profiles').select('full_name, operational_role').eq('account_id', ctx.accountId).eq('user_id', row.closed_by).maybeSingle()
      : Promise.resolve({ data: null, error: null }),
  ])
  for (const [name, r] of [['order', order], ['shipment', shipment], ['logistics', logistics], ['vouchers', vouchers], ['request', request]] as const) {
    if (r.error) return internal(`detail ${name}`, r.error.code)
  }

  // blockers NOW (the stored ones are a snapshot); only meaningful while the candidate is open
  let current: CandidateBlocker[] | null = null
  if (row.status === 'identified') {
    const blockers = await admin.rpc('recovery_candidate_blockers', { p_account: ctx.accountId, p_order: row.order_id })
    if (blockers.error) console.error('[recovery-candidates] current blockers failed:', blockers.error.code)
    else current = blockersOf(blockers.data)
  }

  const o = order.data as { customer_name: string; product: string; destination: string } | null
  const s = shipment.data as { logistic_status: string | null; tracking_state: string | null; pickup_state: string | null } | null
  const q = request.data as { id: string; incident_id: string; situation: string; reason: string; requested_by_name: string; created_at: string } | null
  const who = closer.data as { full_name: string | null; operational_role: string | null } | null

  const history: CandidateHistoryEntry[] = [{ kind: 'identified', at: row.identified_at, by_name: row.identified_by_name, by_role: row.identified_by_role, reason: null }]
  if (row.status !== 'identified' && row.closed_at) {
    history.push({
      kind: row.status,
      at: row.closed_at,
      by_name: row.status === 'dismissed' ? (who?.full_name?.trim() || null) : null,
      by_role: row.status === 'dismissed' ? (who?.operational_role ?? null) : null,
      reason: row.closed_reason,
    })
  }

  return {
    ok: true,
    status: 200,
    body: {
      candidate: {
        id: row.id,
        order_id: row.order_id,
        customer_name: o?.customer_name ?? null,
        reason: row.reason,
        location: row.location,
        status: row.status,
        blockers: blockersOf(row.blockers),
        identified_at: row.identified_at,
        identified_by_name: row.identified_by_name,
        identified_by_role: row.identified_by_role,
        closed_at: row.closed_at,
        closed_reason: row.closed_reason,
        guide_masked: row.guide_masked,
        destination_episode: row.destination_episode,
        rules_version: row.rules_version,
      },
      order: o
        ? {
            customer_name: o.customer_name,
            product: o.product,
            destination: o.destination,
            logistics_status: (logistics.data as { status: string } | null)?.status ?? null,
            has_voucher: ((vouchers.data ?? []) as unknown[]).length > 0,
            shipment_status: s ? (s.logistic_status ?? 'registered') : null,
            tracking_state: s?.tracking_state ?? null,
            pickup_state: s?.pickup_state ?? null,
          }
        : null,
      evidence: pickEvidence(row.evidence),
      current_blockers: current,
      request: q ? { id: q.id, incident_id: q.incident_id, situation: q.situation, reason: q.reason, requested_by_name: q.requested_by_name, created_at: q.created_at } : null,
      history,
      permissions: permissionsFor(row.status, area),
      me: ctx.userId,
    },
  }
}

// ------------------------------------------------------------------------------------------------------------------------------------------
// Dismiss (the only write)
// ------------------------------------------------------------------------------------------------------------------------------------------

const REFUSED: Record<string, number> = { not_found: 404, not_identified: 409 }

export async function dismissCandidate(
  ctx: AccountContext,
  admin: SupabaseClient,
  area: OperationalArea,
  id: string,
  body: Record<string, unknown>,
  env?: Record<string, string | undefined>,
): Promise<ServiceResult<DismissResult>> {
  // Area and deployment variable are checked BEFORE anything is read or called
  if (!dismissAuthorized(area, env)) return fail(403, 'dismiss_not_authorized')
  if (!isUuid(id)) return fail(404, 'not_found')
  const reason = typeof body.reason === 'string' ? body.reason.trim() : ''
  if (!reason) return fail(400, 'reason_required')
  if (reason.length > MAX_DISMISS_REASON) return fail(400, 'reason_too_long')

  // visible to the caller BEFORE the privileged call: unknown and foreign ids are the same answer
  const found = await ctx.supabase.from('recovery_candidates').select('id').eq('account_id', ctx.accountId).eq('id', id).maybeSingle()
  if (found.error) return internal('dismiss lookup', found.error.code)
  if (!found.data) return fail(404, 'not_found')

  const { data, error } = await admin.rpc('dismiss_recovery_candidate', { p_account: ctx.accountId, p_actor: ctx.userId, p_candidate: id, p_reason: reason })
  if (error) {
    if (error.code === '42501') return error.message === 'feature_disabled' ? fail(403, 'feature_disabled') : fail(403, 'forbidden')
    if (error.code === '22023' && error.message === 'invalid_request') return fail(400, 'invalid_request')
    return internal('dismiss_recovery_candidate', error.code)
  }
  const result = data as { ok: boolean; reason?: string; changed?: boolean; status?: string }
  if (!result.ok) {
    if (result.reason === 'disabled') return fail(403, 'feature_disabled')
    return fail(REFUSED[result.reason ?? ''] ?? 409, result.reason ?? 'refused', result.status ? { status: result.status } : undefined)
  }
  return { ok: true, status: 200, body: { ok: true, status: 'dismissed', changed: result.changed === true } }
}
