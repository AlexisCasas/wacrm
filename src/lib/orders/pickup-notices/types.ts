// Fase 3 · F3-02B: what the screen and its routes exchange about the pickup reminders. Safe to import from the browser.
import type { NoticeDeliveryReview } from '@/lib/orders/shalom/notice-delivery-review'

export const NOTICE_KINDS = ['d12_customer', 'd16_customer'] as const
export type NoticeKind = (typeof NOTICE_KINDS)[number]

export const NOTICE_STATUSES = ['blocked', 'pending', 'claimed', 'sending', 'sent', 'failed', 'uncertain', 'excluded'] as const
export type NoticeStatus = (typeof NOTICE_STATUSES)[number]

export const NOTICE_ACTIONS = ['retry', 'confirm_sent', 'confirm_not_sent'] as const
export type NoticeAction = (typeof NOTICE_ACTIONS)[number]

/** The filters of the screen and the statuses each one shows. */
export const NOTICE_VIEWS = {
  all: NOTICE_STATUSES,
  blocked: ['blocked'],
  ready: ['pending', 'claimed', 'sending'],
  sent: ['sent'],
  failed: ['failed', 'uncertain'],
  excluded: ['excluded'],
} as const satisfies Record<string, readonly NoticeStatus[]>
export type NoticeViewId = keyof typeof NOTICE_VIEWS

/** Every reason the database or the sender can record. The screen has a text for each one. */
export const NOTICE_REASONS = [
  'decision_pending', 'decision_rejected', 'template_not_configured', 'invalid_params_config', 'template_not_found', 'template_not_approved',
  'template_category_not_utility', 'template_unsupported_components', 'template_params_mismatch', 'template_changed', 'no_conversation',
  'covered_by_d15_reminder', 'send_disabled', 'no_reliable_date', 'delivery_ambiguous', 'tracking_attention', 'tracking_stale', 'not_due',
  'cancelled', 'picked_up', 'closed', 'guide_change_ambiguous', 'guide_changed', 'not_at_destination', 'window_passed', 'shipment_missing',
  'meta_rejected', 'meta_rate_limited', 'meta_unreachable', 'persist_failed', 'transport_error', 'send_unknown_error',
  'lookup_failed', 'lease_expired_while_sending', 'confirmed_not_sent',
] as const

export const NOTICE_EVENTS = [
  'prepared', 'ready', 'blocked', 'excluded', 'claimed', 'released', 'sending', 'sent', 'failed', 'uncertain', 'retry_scheduled',
  'retry', 'confirm_sent', 'confirm_not_sent',
] as const

export interface NoticePolicyView {
  kind: NoticeKind
  decision: 'undecided' | 'approved' | 'rejected'
  template_name: string | null
  template_language: string | null
  template_params: string[] | null
  /** What the account has synced from Meta for that name and language. Never assumed. */
  template_status: string | null
  template_category: string | null
  /** Why the template cannot be used, or null when it can. */
  template_problem: string | null
}

export interface NoticeRow {
  id: string
  order_id: string
  kind: NoticeKind
  status: NoticeStatus
  reason: string | null
  blockers: string[]
  retryable: boolean
  attempt: number
  customer_name: string | null
  recipient_masked: string | null
  guide_masked: string
  arrival_date: string | null
  due_date: string | null
  template_name: string | null
  template_language: string | null
  variables: string[] | null
  next_attempt_at: string | null
  updated_at: string
  /** Only for `sent`: what Meta's later statuses say. A ledger "sent" is not a delivery. */
  delivery: NoticeDeliveryReview | null
  delivery_error: string | null
}

export interface AdvisorNoticeRow {
  id: string
  order_id: string
  customer_name: string | null
  status: 'sent' | 'skipped'
  skip_reason: string | null
  arrival_date: string
  created_at: string
  read_at: string | null
}

export interface PickupNoticesOverview {
  notify_from: string | null
  account_send_enabled: boolean
  server_send_enabled: boolean
  policies: NoticePolicyView[]
  notices: NoticeRow[]
  advisor: AdvisorNoticeRow[]
  truncated: boolean
}

export interface NoticeHistoryRow {
  id: string
  event: string
  status: NoticeStatus
  reason: string | null
  attempt: number
  by_person: boolean
  created_at: string
}

export interface NoticeSimulation {
  notify_from_missing: boolean
  counts: Array<{ kind: NoticeKind; result: 'ready' | 'blocked' | 'not_due' | 'excluded' | 'recorded'; count: number }>
  sample: Array<{ order_id: string; kind: NoticeKind; result: 'ready' | 'blocked'; blockers: string[]; customer_name: string | null; guide_masked: string; arrival_date: string | null; due_date: string | null }>
}
