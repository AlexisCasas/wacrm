// Server side of the logistics incidents inbox (Fase 3 · F3-01C).
//
//   READS use the CALLER's Supabase client: row-level security of F3-01A (logistics_incidents_access) and of the order tables decides what exists.
//   WRITES call the F3-01A functions with the service role, because only service_role may execute them. The account and the actor always come from
//   the session; the database re-validates both. Nothing the browser sends can name an account or an actor.
import type { SupabaseClient } from '@supabase/supabase-js'
import { NextResponse } from 'next/server'

import { getCurrentAccount, type AccountContext } from '@/lib/auth/account'
import { hasMinRole } from '@/lib/auth/roles'
import { decodeCursor, encodeCursor, idPrefixRange, parseLimit, resolveConfirmedOrdersAccess } from '@/lib/orders/confirmed-orders'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

import {
  INBOX_EVIDENCE_KINDS,
  INCIDENT_ACTIONS,
  INCIDENT_ORIGINS,
  INCIDENT_STATE_FILTERS,
  MAX_EVIDENCE_NOTE,
  MAX_EVIDENCE_PER_ACTION,
  MAX_REASON,
  type IncidentAction,
  type IncidentAssignee,
  type IncidentDetail,
  type IncidentList,
  type IncidentListItem,
  type IncidentOverview,
  type IncidentPermissions,
  type InboxEvidenceKind,
} from './inbox-types'
import { INCIDENT_PRIORITIES, INCIDENT_STATUSES, INCIDENT_TYPE_CODES, type IncidentEvidenceInput, type IncidentRpcResult } from './types'

export type OperationalArea = 'logistics' | 'supervisor'

export type IncidentAccess = { kind: 'disabled' } | { kind: 'forbidden' } | { kind: 'ok'; area: OperationalArea }

/**
 * Feature gate and role, fail-closed: logistics_mvp_enabled, operational area logistics|supervisor, account role agent+, and the account's
 * incidents switch (default off; also "off" when the tables do not exist yet or the lookup fails).
 */
export async function resolveIncidentAccess(ctx: AccountContext): Promise<IncidentAccess> {
  const access = await resolveConfirmedOrdersAccess(ctx)
  if (access.kind !== 'ok') return { kind: access.kind }
  if (!hasMinRole(ctx.role, 'agent')) return { kind: 'forbidden' }
  const { data, error } = await ctx.supabase.from('logistics_incident_settings').select('enabled').eq('account_id', ctx.accountId).maybeSingle()
  if (error) {
    console.error('[incidents] settings lookup failed:', error.code)
    return { kind: 'disabled' }
  }
  return (data as { enabled?: boolean } | null)?.enabled === true ? { kind: 'ok', area: access.operationalRole } : { kind: 'disabled' }
}

export async function authorizeIncidents(): Promise<{ ok: true; ctx: AccountContext; area: OperationalArea } | { ok: false; response: NextResponse }> {
  const ctx = await getCurrentAccount()
  const access = await resolveIncidentAccess(ctx)
  if (access.kind === 'disabled') return { ok: false, response: NextResponse.json({ error: 'feature_disabled' }, { status: 403 }) }
  if (access.kind === 'forbidden') return { ok: false, response: NextResponse.json({ error: 'operational_role_required' }, { status: 403 }) }
  return { ok: true, ctx, area: access.area }
}

// ------------------------------------------------------------------------------------------------------------------------------------------
// List
// ------------------------------------------------------------------------------------------------------------------------------------------

const LIST_COLUMNS =
  'id, type_code, subject_kind, order_id, document_id, cause, priority, status, assignee_user_id, assignee_name, detected_at, updated_at, row_version, reopen_count'

type IncidentRow = Omit<IncidentListItem, 'type_title' | 'customer_name'>

const BOARD_COLUMNS = `${LIST_COLUMNS}, work_state, origin, problem_at, problem_at_known, condition_present`

/** The instant a Lima calendar day starts, `days` later. Null when the text is not a real day. */
function limaDay(value: string, days = 0): string | null {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return null
  const start = new Date(`${value}T05:00:00Z`)
  if (Number.isNaN(start.getTime()) || start.toISOString().slice(0, 10) !== value) return null
  return new Date(start.getTime() + days * 86_400_000).toISOString()
}

const oneOf = <T extends string>(list: readonly T[], value: string): value is T => (list as readonly string[]).includes(value)

const internal = (what: string, code: string | undefined) => {
  console.error(`[incidents] ${what} failed:`, code)
  return fail(500, 'internal_error')
}

async function typeTitles(supabase: SupabaseClient): Promise<Map<string, string>> {
  const { data } = await supabase.from('logistics_incident_types').select('code, title')
  return new Map(((data ?? []) as Array<{ code: string; title: string }>).map((t) => [t.code, t.title]))
}

/** Order and shipment context available to this caller (RLS + account). Read-only, batched by page. */
async function orderContext(ctx: AccountContext, orderIds: string[]) {
  const orders = new Map<string, { customer_name: string; product: string | null }>()
  const shipmentStatuses = new Map<string, string>()
  if (orderIds.length === 0) return { orders, shipmentStatuses }

  const [ordersResult, shipmentsResult] = await Promise.all([
    ctx.supabase.from('order_confirmations').select('id, customer_name, product').eq('account_id', ctx.accountId).in('id', orderIds),
    ctx.supabase.from('order_shipments').select('order_id, logistic_status').eq('account_id', ctx.accountId).in('order_id', orderIds),
  ])
  // Missing permissions/data never become invented facts. Incident listing still works.
  if (!ordersResult.error) {
    for (const o of (ordersResult.data ?? []) as Array<{ id: string; customer_name: string; product: string | null }>) {
      orders.set(o.id, { customer_name: o.customer_name, product: o.product })
    }
  }
  if (!shipmentsResult.error) {
    for (const shipment of (shipmentsResult.data ?? []) as Array<{ order_id: string; logistic_status: string | null }>) {
      if (shipment.logistic_status) shipmentStatuses.set(shipment.order_id, shipment.logistic_status)
    }
  }
  return { orders, shipmentStatuses }
}

export async function listIncidents(ctx: AccountContext, params: URLSearchParams): Promise<ServiceResult<IncidentList>> {
  const limit = parseLimit(params.get('limit'))
  if (limit === null) return fail(400, 'invalid_limit')

  const status = params.get('status') ?? ''
  if (status && !oneOf(INCIDENT_STATUSES, status)) return fail(400, 'invalid_status')
  const type = params.get('type') ?? ''
  if (type && !oneOf(INCIDENT_TYPE_CODES, type)) return fail(400, 'invalid_type')
  const priority = params.get('priority') ?? ''
  if (priority && !oneOf(INCIDENT_PRIORITIES, priority)) return fail(400, 'invalid_priority')
  const assignee = params.get('assignee') ?? ''
  if (assignee && assignee !== 'me' && assignee !== 'none' && !isUuid(assignee)) return fail(400, 'invalid_assignee')

  // Search is by ORDER (or voucher) reference only: a full id or a prefix of at least 8 hex characters. The text never reaches the filter.
  const q = (params.get('q') ?? '').trim()
  const range = q ? idPrefixRange(q) : null
  if (q && !range) return fail(400, 'invalid_search')

  // The board view (working state, origin, problem date) is only read when the caller asks with `state`.
  const state = params.get('state') ?? ''
  if (state && !oneOf(INCIDENT_STATE_FILTERS, state)) return fail(400, 'invalid_status')
  const origin = params.get('origin') ?? ''
  if (origin && !oneOf(INCIDENT_ORIGINS, origin)) return fail(400, 'invalid_origin')
  const dates: Record<'detected_from' | 'detected_to' | 'problem_from' | 'problem_to', string | null> = {
    detected_from: null,
    detected_to: null,
    problem_from: null,
    problem_to: null,
  }
  for (const key of Object.keys(dates) as Array<keyof typeof dates>) {
    const value = params.get(key)
    if (!value) continue
    // `to` includes the whole day
    dates[key] = limaDay(value, key.endsWith('_to') ? 1 : 0)
    if (!dates[key]) return fail(400, 'invalid_date')
  }
  const board = Boolean(state)
  if (!board && (origin || Object.values(dates).some(Boolean))) return fail(400, 'state_required')

  const rawCursor = params.get('cursor')
  const cursor = rawCursor ? decodeCursor(rawCursor) : null
  if (rawCursor && !cursor) return fail(400, 'invalid_cursor')

  let query = ctx.supabase
    .from(board ? 'logistics_incident_board' : 'logistics_incidents')
    .select(board ? BOARD_COLUMNS : LIST_COLUMNS)
    .eq('account_id', ctx.accountId)
    // Preserve historical financial rows without exposing AUD-14 in the logistics inbox.
    .neq('type_code', 'AUD-14')
  if (state === 'open') query = query.neq('status', 'resolved')
  else if (state && state !== 'all') query = query.eq('work_state', state)
  if (origin) query = query.eq('origin', origin)
  if (dates.detected_from) query = query.gte('detected_at', dates.detected_from)
  if (dates.detected_to) query = query.lt('detected_at', dates.detected_to)
  if (dates.problem_from) query = query.gte('problem_at', dates.problem_from)
  if (dates.problem_to) query = query.lt('problem_at', dates.problem_to)
  if (status) query = query.eq('status', status)
  if (type) query = query.eq('type_code', type)
  if (priority) query = query.eq('priority', priority)
  if (assignee === 'none') query = query.is('assignee_user_id', null)
  else if (assignee) query = query.eq('assignee_user_id', assignee === 'me' ? ctx.userId : assignee)
  if (range) query = query.or(`and(order_id.gte.${range.lo},order_id.lte.${range.hi}),and(document_id.gte.${range.lo},document_id.lte.${range.hi})`)
  if (cursor) query = query.or(`detected_at.lt.${cursor.t},and(detected_at.eq.${cursor.t},id.lt.${cursor.id})`)

  const { data, error } = await query.order('detected_at', { ascending: false }).order('id', { ascending: false }).limit(limit + 1)
  if (error) return internal('list', error.code)

  const rows = (data ?? []) as unknown as IncidentRow[]
  const page = rows.slice(0, limit)
  const [titles, context] = await Promise.all([typeTitles(ctx.supabase), orderContext(ctx, [...new Set(page.flatMap((r) => (r.order_id ? [r.order_id] : [])))])])
  const last = page[page.length - 1]
  let overview: IncidentOverview | null = null
  if (board && !cursor) {
    const counted = await ctx.supabase.rpc('logistics_incident_overview', {
      p_account: ctx.accountId,
      p_state: state === 'all' ? null : state,
      p_type: type || null,
      p_priority: priority || null,
      p_assignee: assignee && assignee !== 'none' ? (assignee === 'me' ? ctx.userId : assignee) : null,
      p_unassigned: assignee === 'none',
      p_origin: origin || null,
      p_detected_from: dates.detected_from,
      p_detected_to: dates.detected_to,
      p_problem_from: dates.problem_from,
      p_problem_to: dates.problem_to,
      p_ref_lo: range?.lo ?? null,
      p_ref_hi: range?.hi ?? null,
    })
    // counts are an extra: the list still works without them, and they are never guessed
    if (counted.error) console.error('[incidents] overview failed:', counted.error.code)
    else overview = counted.data as IncidentOverview
  }
  return {
    ok: true,
    status: 200,
    body: {
      incidents: page.map((r) => ({
        ...r,
        type_title: titles.get(r.type_code) ?? r.type_code,
        customer_name: r.order_id ? (context.orders.get(r.order_id)?.customer_name ?? null) : null,
        product: r.order_id ? (context.orders.get(r.order_id)?.product ?? null) : null,
        shalom_status: r.order_id ? (context.shipmentStatuses.get(r.order_id) ?? null) : null,
      })),
      ...(board ? { overview } : {}),
      next_cursor: rows.length > limit && last ? encodeCursor({ t: last.detected_at, id: last.id }) : null,
      me: ctx.userId,
    },
  }
}

/** Members of the account who can be responsible (the same rule the database applies). Names only, never emails. */
export async function listAssignees(ctx: AccountContext): Promise<ServiceResult<{ assignees: IncidentAssignee[] }>> {
  const { data, error } = await ctx.supabase
    .from('profiles')
    .select('user_id, full_name, operational_role')
    .eq('account_id', ctx.accountId)
    .in('operational_role', ['logistics', 'supervisor'])
    .in('account_role', ['owner', 'admin', 'agent'])
    .order('full_name', { ascending: true })
    .limit(200)
  if (error) return internal('assignees', error.code)
  const rows = (data ?? []) as Array<{ user_id: string; full_name: string | null; operational_role: OperationalArea }>
  return {
    ok: true,
    status: 200,
    body: { assignees: rows.map((p) => ({ user_id: p.user_id, name: p.full_name?.trim() || p.user_id.slice(0, 8), operational_role: p.operational_role })) },
  }
}

// ------------------------------------------------------------------------------------------------------------------------------------------
// Detail
// ------------------------------------------------------------------------------------------------------------------------------------------

export function permissionsFor(
  area: OperationalArea,
  me: string,
  incident: { status: IncidentListItem['status']; assignee_user_id: string | null },
): IncidentPermissions {
  const supervisor = area === 'supervisor'
  const open = incident.status !== 'resolved'
  const mine = incident.assignee_user_id === me
  return {
    take: open && !mine && (supervisor || incident.assignee_user_id === null),
    assign: open && supervisor,
    resolve: incident.status === 'in_progress' && (supervisor || mine),
    reopen: incident.status === 'resolved',
    evidence: open,
    dismiss: open && supervisor,
  }
}

async function readIncident(ctx: AccountContext, id: string) {
  return ctx.supabase
    .from('logistics_incidents')
    .select(`${LIST_COLUMNS}, area, action, resolution, resolved_at, resolved_by_name`)
    .eq('account_id', ctx.accountId)
    .eq('id', id)
    .maybeSingle()
}

export async function getIncidentDetail(ctx: AccountContext, area: OperationalArea, id: string): Promise<ServiceResult<IncidentDetail>> {
  if (!isUuid(id)) return fail(404, 'not_found')
  const { data, error } = await readIncident(ctx, id)
  if (error) return internal('detail', error.code)
  if (!data) return fail(404, 'not_found')
  const row = data as unknown as IncidentRow & Pick<IncidentDetail['incident'], 'area' | 'action' | 'resolution' | 'resolved_at' | 'resolved_by_name'>

  const [titles, order, documents, events, evidence] = await Promise.all([
    typeTitles(ctx.supabase),
    row.order_id
      ? ctx.supabase.from('order_confirmations').select('id, customer_name, product, price, destination').eq('account_id', ctx.accountId).eq('id', row.order_id).maybeSingle()
      : Promise.resolve({ data: null, error: null }),
    row.order_id || row.document_id
      ? (() => {
          const base = ctx.supabase.from('order_documents').select('id, kind, status, created_at').eq('account_id', ctx.accountId)
          return (row.order_id ? base.eq('order_id', row.order_id) : base.eq('id', row.document_id as string)).order('created_at', { ascending: false }).limit(20)
        })()
      : Promise.resolve({ data: [], error: null }),
    ctx.supabase
      .from('logistics_incident_events')
      .select('id, version, event_type, from_status, to_status, actor_name, actor_role, reason, detail, created_at')
      .eq('account_id', ctx.accountId)
      .eq('incident_id', id)
      .order('version', { ascending: false })
      .limit(200),
    ctx.supabase
      .from('logistics_incident_evidence')
      .select('id, event_id, kind, ref_id, note, created_at')
      .eq('account_id', ctx.accountId)
      .eq('incident_id', id)
      .order('created_at', { ascending: false })
      .limit(200),
  ])
  if (events.error) return internal('history', events.error.code)
  if (evidence.error) return internal('evidence', evidence.error.code)

  const o = order.data as { id: string; customer_name: string; product: string; price: number | string; destination: string } | null
  type EventRow = IncidentDetail['events'][number] & { actor_role: string; detail: { previous_resolution?: unknown; trigger?: unknown } | null }
  return {
    ok: true,
    status: 200,
    body: {
      incident: { ...row, type_title: titles.get(row.type_code) ?? row.type_code, customer_name: o?.customer_name ?? null },
      order: o ? { id: o.id, customer_name: o.customer_name, product: o.product, total: Number(o.price), destination: o.destination } : null,
      documents: (documents.data ?? []) as IncidentDetail['documents'],
      // newest 200, shown oldest first; only the listed keys of `detail` leave the server
      events: ((events.data ?? []) as unknown as EventRow[]).reverse().map((e) => ({
        id: e.id,
        version: e.version,
        event_type: e.event_type,
        from_status: e.from_status,
        to_status: e.to_status,
        actor_name: e.actor_role === 'system' ? null : e.actor_name,
        reason: e.reason,
        previous_resolution: typeof e.detail?.previous_resolution === 'string' ? e.detail.previous_resolution : null,
        trigger: e.detail?.trigger === 'new_instance' || e.detail?.trigger === 'returned' ? e.detail.trigger : null,
        created_at: e.created_at,
      })),
      evidence: ((evidence.data ?? []) as unknown as IncidentDetail['evidence']).reverse(),
      permissions: permissionsFor(area, ctx.userId, row),
      me: ctx.userId,
    },
  }
}

// ------------------------------------------------------------------------------------------------------------------------------------------
// Actions
// ------------------------------------------------------------------------------------------------------------------------------------------

const REQUEST_KEY = /^[A-Za-z0-9._-]{8,80}$/

/** The shape only: null when anything is off. Ownership is checked separately. */
export function parseEvidence(value: unknown): IncidentEvidenceInput[] | null {
  if (!Array.isArray(value) || value.length > MAX_EVIDENCE_PER_ACTION) return null
  const items: IncidentEvidenceInput[] = []
  for (const raw of value) {
    if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) return null
    const { kind, ref_id: refId, note, ...rest } = raw as Record<string, unknown>
    if (Object.keys(rest).length > 0 || typeof kind !== 'string' || !oneOf(INBOX_EVIDENCE_KINDS, kind)) return null
    if (note !== undefined && (typeof note !== 'string' || note.length > MAX_EVIDENCE_NOTE)) return null
    const text = typeof note === 'string' ? note.trim() : ''
    if (kind === 'note') {
      if (!text || refId !== undefined) return null
      items.push({ kind, note: text })
    } else {
      if (!isUuid(refId)) return null
      items.push({ kind, ref_id: refId as string, ...(text ? { note: text } : {}) })
    }
  }
  return items
}

const REFERENCE_TABLE: Record<Exclude<InboxEvidenceKind, 'note'>, string> = {
  order_document: 'order_documents',
  payment: 'order_payments',
  logistics_event: 'order_logistics_events',
  shipment_event: 'order_shipment_events',
}

/**
 * Stricter than the database (which only checks the account): a reference must belong to the incident's OWN order, or be its own voucher, and
 * be readable by the caller. A foreign, an unrelated and a missing id get the same answer.
 */
export async function evidenceBelongsToIncident(
  ctx: AccountContext,
  incident: { order_id: string | null; document_id: string | null },
  items: IncidentEvidenceInput[],
): Promise<boolean> {
  for (const item of items) {
    if (item.kind === 'note') continue
    if (item.kind === 'message') return false
    const isOwnDocument = item.kind === 'order_document' && item.ref_id === incident.document_id
    if (!isOwnDocument && !incident.order_id) return false
    let query = ctx.supabase.from(REFERENCE_TABLE[item.kind]).select('id').eq('account_id', ctx.accountId).eq('id', item.ref_id)
    if (!isOwnDocument) query = query.eq('order_id', incident.order_id as string)
    const { data, error } = await query.maybeSingle()
    if (error || !data) return false
  }
  return true
}

const RAISED: Record<string, number> = {
  invalid_request: 400,
  reason_required: 400,
  resolution_required: 400,
  evidence_required: 400,
  invalid_evidence: 400,
  request_key_conflict: 409,
}

const text = (value: unknown): string | null => {
  const t = typeof value === 'string' ? value.trim() : ''
  return t && t.length <= MAX_REASON ? t : null
}

export interface ActionBody {
  ok: true
  status: IncidentListItem['status']
  row_version: number
  /** False when this exact request had already been applied (a repeated submit). */
  changed: boolean
}

export async function runIncidentAction(ctx: AccountContext, admin: SupabaseClient, incidentId: string, body: Record<string, unknown>): Promise<ServiceResult<ActionBody>> {
  if (!isUuid(incidentId)) return fail(404, 'not_found')
  const action = body.action
  if (typeof action !== 'string' || !oneOf(INCIDENT_ACTIONS, action)) return fail(400, 'invalid_action')
  if (typeof body.request_key !== 'string' || !REQUEST_KEY.test(body.request_key)) return fail(400, 'invalid_request_key')
  const requestKey = `ui:${body.request_key}`

  const version = body.expected_version
  if (action !== 'evidence' && !(typeof version === 'number' && Number.isInteger(version) && version >= 1)) return fail(400, 'invalid_version')

  let evidence: IncidentEvidenceInput[] | null = null
  if (action === 'resolve' || action === 'reopen' || action === 'evidence') {
    const given = body.evidence === undefined ? [] : parseEvidence(body.evidence)
    if (given === null) return fail(400, 'invalid_evidence')
    if (action !== 'resolve' && given.length === 0) return fail(400, 'evidence_required')
    evidence = given.length > 0 ? given : null
  }

  // The incident must be visible to the caller BEFORE the privileged call: unknown and foreign ids are the same answer.
  const found = await readIncident(ctx, incidentId)
  if (found.error) return internal('action lookup', found.error.code)
  if (!found.data) return fail(404, 'not_found')
  const incident = found.data as unknown as { order_id: string | null; document_id: string | null }
  if (evidence && !(await evidenceBelongsToIncident(ctx, incident, evidence))) return fail(400, 'invalid_evidence')

  const base = { p_account: ctx.accountId, p_actor: ctx.userId, p_request_key: requestKey, p_incident: incidentId }
  let call: [string, Record<string, unknown>]
  const request: IncidentAction = action
  if (request === 'take') {
    call = ['assign_logistics_incident', { ...base, p_expected_version: version, p_assignee: ctx.userId }]
  } else if (request === 'assign') {
    if (typeof body.assignee_user_id !== 'string' || !isUuid(body.assignee_user_id)) return fail(400, 'invalid_assignee')
    call = ['assign_logistics_incident', { ...base, p_expected_version: version, p_assignee: body.assignee_user_id }]
  } else if (request === 'resolve') {
    const resolution = text(body.resolution)
    if (!resolution) return fail(400, 'resolution_required')
    call = ['resolve_logistics_incident', { ...base, p_expected_version: version, p_resolution: resolution, p_evidence: evidence }]
  } else if (request === 'dismiss') {
    const reason = text(body.reason)
    if (!reason || reason.length > 480) return fail(400, 'reason_required')
    call = ['dismiss_logistics_incident', { ...base, p_expected_version: version, p_reason: reason }]
  } else if (request === 'reopen') {
    const reason = text(body.reason)
    if (!reason) return fail(400, 'reason_required')
    call = ['reopen_logistics_incident', { ...base, p_expected_version: version, p_reason: reason, p_evidence: evidence }]
  } else {
    call = ['add_logistics_incident_evidence', { ...base, p_evidence: evidence }]
  }

  const { data, error } = await admin.rpc(call[0], call[1])
  if (error) {
    if (error.code === '42501') return error.message === 'feature_disabled' ? fail(403, 'feature_disabled') : fail(403, 'forbidden')
    if (error.code === '22023' && RAISED[error.message]) return fail(RAISED[error.message], error.message)
    // D03: a late-cancellation case stays open while the advance has no decision.
    if (error.code === 'P0001' && error.message === 'advance_decision_pending') return fail(409, 'advance_decision_pending')
    // F3-03B: with decisions switched on, a late-cancellation case does not close without its approval or rejection.
    if (error.code === 'P0001' && error.message === 'late_decision_pending') return fail(409, 'late_decision_pending')
    return internal(call[0], error.code)
  }
  const result = data as IncidentRpcResult
  // business refusals (stale_version, supervisor_required, ...) wrote nothing
  if (!result.ok) return fail(409, result.reason, { row_version: result.row_version })
  return { ok: true, status: 200, body: { ok: true, status: result.status, row_version: result.row_version, changed: result.changed } }
}
