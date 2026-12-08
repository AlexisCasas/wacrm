// Server side of the pickup reminders screen (Fase 3 · F3-02B). Logistics / Supervisor only. Reads of the ledger use the CALLER's client
// (row-level security); preparing and acting call service_role functions with account and actor taken from the session. Nothing here sends,
// approves an event, chooses a template or switches anything on.
import type { SupabaseClient } from '@supabase/supabase-js'

import type { AccountContext } from '@/lib/auth/account'
import { denyUnlessLogisticsInDatabase, resolveLogisticsAccess } from '@/lib/orders/logistics/access'
import { fail, mapRpcError, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'
import { reconcileShipmentNotice } from '@/lib/orders/shalom/notice-delivery-review'

import { pickupNoticeSendServerEnabled } from './dispatcher'
import {
  NOTICE_ACTIONS,
  NOTICE_KINDS,
  NOTICE_VIEWS,
  type AdvisorNoticeRow,
  type NoticeAction,
  type NoticeHistoryRow,
  type NoticePolicyView,
  type NoticeRow,
  type NoticeSimulation,
  type NoticeViewId,
  type PickupNoticesOverview,
} from './types'

export const NOTICE_PAGE = 100

const internal = (what: string, code: string | undefined) => {
  console.error(`[pickup-notices] ${what} failed:`, code)
  return fail(500, 'internal_error')
}

/** One gate for every operation. A missing table, missing row or read error all mean disabled. */
export async function refusePickupNotices(ctx: AccountContext, admin: Pick<SupabaseClient, 'from'>) {
  const access = await resolveLogisticsAccess(ctx)
  if (access.kind === 'disabled') return fail(403, 'feature_disabled')
  if (access.kind !== 'ok') return fail(403, 'operational_role_required')
  const denied = await denyUnlessLogisticsInDatabase(ctx)
  if (denied) return fail(denied.status, denied.error)
  const { data, error } = await admin.from('shalom_pickup_notice_settings').select('enabled').eq('account_id', ctx.accountId).maybeSingle()
  if (error || (data as { enabled?: boolean } | null)?.enabled !== true) return fail(403, 'feature_disabled')
  return null
}

export const parseView = (value: string | null): NoticeViewId => (value && Object.hasOwn(NOTICE_VIEWS, value) ? (value as NoticeViewId) : 'all')

async function policyViews(admin: SupabaseClient, accountId: string): Promise<NoticePolicyView[] | null> {
  const stored = await admin.from('shalom_pickup_notice_policies').select('kind, decision, template_name, template_language, template_params').eq('account_id', accountId)
  if (stored.error) return null
  const byKind = new Map((stored.data ?? []).map((row) => [(row as { kind: string }).kind, row as Omit<NoticePolicyView, 'template_status' | 'template_category' | 'template_problem'>]))
  const out: NoticePolicyView[] = []
  for (const kind of NOTICE_KINDS) {
    const row = byKind.get(kind) ?? { kind, decision: 'undecided' as const, template_name: null, template_language: null, template_params: null }
    const check = await admin.rpc('shalom_pickup_notice_template', { p_account: accountId, p_name: row.template_name, p_language: row.template_language, p_params: row.template_params })
    if (check.error) return null
    const found = ((check.data ?? []) as Array<{ reason: string | null; status: string | null; category: string | null }>)[0]
    out.push({ ...row, template_status: found?.status ?? null, template_category: found?.category ?? null, template_problem: found ? found.reason : 'template_not_found' })
  }
  return out
}

async function customerNames(admin: SupabaseClient, accountId: string, orderIds: string[]): Promise<Map<string, string>> {
  if (orderIds.length === 0) return new Map()
  const { data } = await admin.from('order_confirmations').select('id, customer_name').eq('account_id', accountId).in('id', orderIds)
  return new Map((data ?? []).map((o) => [(o as { id: string }).id, (o as { customer_name: string }).customer_name]))
}

type StoredNotice = Omit<NoticeRow, 'customer_name' | 'delivery' | 'delivery_error'> & { conversation_id: string | null; message_row_id: string | null; wamid: string | null }
type StoredMessage = { id: string; conversation_id: string; message_id: string | null; sender_type: string; status: string | null; delivery_error_code: number | null; delivery_error_title: string | null; conversations: { account_id: string } | { account_id: string }[] }

export async function readPickupNotices(ctx: AccountContext, admin: SupabaseClient, view: NoticeViewId): Promise<ServiceResult<PickupNoticesOverview>> {
  const refused = await refusePickupNotices(ctx, admin)
  if (refused) return refused
  const settings = await ctx.supabase.from('shalom_pickup_notice_settings').select('notify_from, send_enabled').eq('account_id', ctx.accountId).maybeSingle()
  if (settings.error) return internal('settings', settings.error.code)
  const listed = await ctx.supabase
    .from('shalom_pickup_notices')
    .select('id, order_id, kind, status, reason, blockers, retryable, attempt, recipient_masked, guide_masked, arrival_date, due_date, template_name, template_language, variables, next_attempt_at, updated_at, conversation_id, message_row_id, wamid')
    .eq('account_id', ctx.accountId)
    .in('status', [...NOTICE_VIEWS[view]])
    .order('updated_at', { ascending: false })
    .order('id')
    .limit(NOTICE_PAGE + 1)
  if (listed.error) return internal('list', listed.error.code)
  const rows = ((listed.data ?? []) as unknown as StoredNotice[]).slice(0, NOTICE_PAGE)

  const advisorRows = await ctx.supabase
    .from('shalom_pickup_advisor_notices')
    .select('id, order_id, status, skip_reason, arrival_date, created_at, notification_id')
    .eq('account_id', ctx.accountId)
    .order('created_at', { ascending: false })
    .limit(25)
  if (advisorRows.error) return internal('advisor', advisorRows.error.code)
  const advisor = (advisorRows.data ?? []) as unknown as Array<Omit<AdvisorNoticeRow, 'customer_name' | 'read_at'> & { notification_id: string | null }>

  const names = await customerNames(admin, ctx.accountId, [...new Set([...rows.map((r) => r.order_id), ...advisor.map((a) => a.order_id)])])

  // Meta's later statuses live on the message of the chat, not on the ledger. Looked up only for what was sent, always inside the account.
  const messageIds = rows.filter((r) => r.status === 'sent' && r.message_row_id).map((r) => r.message_row_id as string)
  const messages = new Map<string, StoredMessage>()
  if (messageIds.length > 0) {
    const found = await admin
      .from('messages')
      .select('id, conversation_id, message_id, sender_type, status, delivery_error_code, delivery_error_title, conversations!inner(account_id)')
      .eq('conversations.account_id', ctx.accountId)
      .in('id', messageIds)
    if (found.error) return internal('messages', found.error.code)
    for (const m of (found.data ?? []) as unknown as StoredMessage[]) messages.set(m.id, m)
  }

  // only whether the advisor opened it; never the text of someone else's notification
  const notificationIds = advisor.flatMap((a) => (a.notification_id ? [a.notification_id] : []))
  const reads = new Map<string, string | null>()
  if (notificationIds.length > 0) {
    const found = await admin.from('notifications').select('id, read_at').eq('account_id', ctx.accountId).in('id', notificationIds)
    for (const n of (found.data ?? []) as Array<{ id: string; read_at: string | null }>) reads.set(n.id, n.read_at)
  }

  const policies = await policyViews(admin, ctx.accountId)
  if (!policies) return internal('policies', undefined)
  const cfg = settings.data as { notify_from: string | null; send_enabled: boolean } | null

  return {
    ok: true,
    status: 200,
    body: {
      notify_from: cfg?.notify_from ?? null,
      account_send_enabled: cfg?.send_enabled === true,
      server_send_enabled: pickupNoticeSendServerEnabled(),
      policies,
      truncated: (listed.data?.length ?? 0) > NOTICE_PAGE,
      notices: rows.map(({ conversation_id, message_row_id, wamid, ...row }) => {
        const message = message_row_id ? messages.get(message_row_id) : undefined
        const owner = message ? (Array.isArray(message.conversations) ? message.conversations[0] : message.conversations) : undefined
        const delivery = row.status === 'sent'
          ? reconcileShipmentNotice(
              { accountId: ctx.accountId, conversationId: conversation_id, messageRowId: message_row_id, wamid, status: 'sent' },
              message ? { id: message.id, accountId: owner?.account_id ?? '', conversationId: message.conversation_id, messageId: message.message_id, senderType: message.sender_type, status: message.status as never } : null,
            )
          : null
        return {
          ...row,
          customer_name: names.get(row.order_id) ?? null,
          delivery,
          delivery_error: delivery === 'delivery_failed_after_acceptance'
            ? [message?.delivery_error_code, message?.delivery_error_title].filter(Boolean).join(' · ') || null
            : null,
        }
      }),
      advisor: advisor.map(({ notification_id, ...a }) => ({ ...a, customer_name: names.get(a.order_id) ?? null, read_at: notification_id ? reads.get(notification_id) ?? null : null })),
    },
  }
}

export async function readNoticeHistory(ctx: AccountContext, admin: SupabaseClient, noticeId: string): Promise<ServiceResult<{ events: NoticeHistoryRow[] }>> {
  const refused = await refusePickupNotices(ctx, admin)
  if (refused) return refused
  if (!isUuid(noticeId)) return fail(400, 'invalid_notice_id')
  const { data, error } = await ctx.supabase
    .from('shalom_pickup_notice_events')
    .select('id, event, status, reason, attempt, actor_user_id, created_at')
    .eq('account_id', ctx.accountId)
    .eq('notice_id', noticeId)
    .order('created_at', { ascending: true })
    .limit(200)
  if (error) return internal('history', error.code)
  const events = (data ?? []) as unknown as Array<Omit<NoticeHistoryRow, 'by_person'> & { actor_user_id: string | null }>
  if (events.length === 0) return fail(404, 'not_found')
  return { ok: true, status: 200, body: { events: events.map(({ actor_user_id, ...e }) => ({ ...e, by_person: actor_user_id !== null })) } }
}

export async function simulatePickupNotices(ctx: AccountContext, admin: SupabaseClient): Promise<ServiceResult<NoticeSimulation>> {
  const refused = await refusePickupNotices(ctx, admin)
  if (refused) return refused
  const { data, error } = await admin.rpc('simulate_shalom_pickup_notices', { p_account: ctx.accountId })
  if (error) return mapRpcError(error)
  return { ok: true, status: 200, body: data as NoticeSimulation }
}

export async function preparePickupNotices(ctx: AccountContext, admin: SupabaseClient): Promise<ServiceResult<{ created: number; changed: number; ready: number; blocked: number; has_more: boolean }>> {
  const refused = await refusePickupNotices(ctx, admin)
  if (refused) return refused
  const { data, error } = await admin.rpc('prepare_shalom_pickup_notices', { p_account: ctx.accountId, p_actor: ctx.userId })
  if (error) return mapRpcError(error)
  const out = data as { ok: boolean; reason?: string; created: number; changed: number; ready: number; blocked: number; has_more: boolean }
  if (!out.ok) return fail(409, out.reason ?? 'rejected')
  return { ok: true, status: 200, body: { created: out.created, changed: out.changed, ready: out.ready, blocked: out.blocked, has_more: out.has_more } }
}

export async function actOnPickupNotice(ctx: AccountContext, admin: SupabaseClient, noticeId: string, action: unknown): Promise<ServiceResult<{ status: string }>> {
  const refused = await refusePickupNotices(ctx, admin)
  if (refused) return refused
  if (!isUuid(noticeId)) return fail(400, 'invalid_notice_id')
  if (!(NOTICE_ACTIONS as readonly unknown[]).includes(action)) return fail(400, 'invalid_action')
  const { data, error } = await admin.rpc('act_on_shalom_pickup_notice', { p_account: ctx.accountId, p_actor: ctx.userId, p_notice: noticeId, p_action: action as NoticeAction })
  if (error) return mapRpcError(error)
  const out = data as { ok: boolean; reason?: string; status?: string }
  if (!out.ok) return fail(out.reason === 'not_found' ? 404 : 409, out.reason ?? 'rejected')
  return { ok: true, status: 200, body: { status: out.status ?? 'pending' } }
}
