// Client-safe shapes of the logistics incidents inbox (Fase 3 · F3-01C). No server import here.
import type { IncidentArea, IncidentEventType, IncidentEvidenceKind, IncidentPriority, IncidentStatus, IncidentSubjectKind, IncidentTypeCode } from './types'

/** Evidence the screen may send. `message` is deliberately left out: a logistics member may not be allowed to read that chat. */
export const INBOX_EVIDENCE_KINDS = ['note', 'order_document', 'payment', 'logistics_event', 'shipment_event'] as const
export type InboxEvidenceKind = (typeof INBOX_EVIDENCE_KINDS)[number]

export const INCIDENT_ACTIONS = ['take', 'assign', 'resolve', 'reopen', 'evidence', 'dismiss'] as const
export type IncidentAction = (typeof INCIDENT_ACTIONS)[number]

/** Working states of the screen. They are derived in the database from the three stored statuses: no status was added. */
export const INCIDENT_WORK_STATES = ['pending', 'investigating', 'in_progress', 'reopened', 'resolved', 'dismissed'] as const
export type IncidentWorkState = (typeof INCIDENT_WORK_STATES)[number]
/** `open` = everything still unsolved. */
export const INCIDENT_STATE_FILTERS = ['open', ...INCIDENT_WORK_STATES, 'all'] as const
export const INCIDENT_ORIGINS = ['historical', 'new'] as const
export type IncidentOrigin = (typeof INCIDENT_ORIGINS)[number]

export const MAX_EVIDENCE_PER_ACTION = 5
export const MAX_EVIDENCE_NOTE = 1000
export const MAX_REASON = 500

export interface IncidentListItem {
  id: string
  type_code: IncidentTypeCode
  type_title: string
  cause: string | null
  subject_kind: IncidentSubjectKind
  order_id: string | null
  /** Null when there is no order or the caller may not see it. */
  customer_name: string | null
  /** Optional read-only context; absent when RLS does not expose the order. */
  product?: string | null
  /** Current stored Shalom logistics status; not a live lookup or an arrival date. */
  shalom_status?: string | null
  document_id: string | null
  priority: IncidentPriority
  status: IncidentStatus
  assignee_user_id: string | null
  assignee_name: string | null
  detected_at: string
  updated_at: string
  row_version: number
  reopen_count: number
  /** The next five only come from the board view (requests with `state`). */
  work_state?: IncidentWorkState
  origin?: IncidentOrigin
  problem_at?: string
  /** False when no source records when the problem started: `problem_at` is then the detection date. */
  problem_at_known?: boolean
  /** False when the data no longer shows the problem. It still needs a person to verify and close it. */
  condition_present?: boolean | null
}

/** Counts of every incident matching the filters, not of the loaded page. */
export interface IncidentOverview {
  incidents: number
  orders: number
  high: number
  unassigned: number
  in_progress: number
  historical: number
}

export interface IncidentList {
  /** Null when the counts could not be read; absent when not requested. */
  overview?: IncidentOverview | null
  incidents: IncidentListItem[]
  next_cursor: string | null
  me: string
}

export interface IncidentAssignee {
  user_id: string
  name: string
  operational_role: 'logistics' | 'supervisor'
}

export interface IncidentEventView {
  id: string
  version: number
  event_type: IncidentEventType
  from_status: IncidentStatus | null
  to_status: IncidentStatus
  /** Null for the detection engine. */
  actor_name: string | null
  reason: string | null
  previous_resolution: string | null
  trigger: 'new_instance' | 'returned' | null
  created_at: string
}

export interface IncidentEvidenceView {
  id: string
  event_id: string
  kind: IncidentEvidenceKind
  ref_id: string | null
  note: string | null
  created_at: string
}

export interface IncidentOrderSummary {
  id: string
  customer_name: string
  product: string
  total: number
  destination: string
}

export interface IncidentDocumentOption {
  id: string
  kind: 'voucher' | 'evidence'
  status: string
  created_at: string
}

export interface IncidentPermissions {
  take: boolean
  assign: boolean
  resolve: boolean
  reopen: boolean
  evidence: boolean
  /** Supervisors: close it as not being a real incident. */
  dismiss?: boolean
}

export interface IncidentDetail {
  incident: IncidentListItem & {
    area: IncidentArea
    action: string | null
    resolution: string | null
    resolved_at: string | null
    resolved_by_name: string | null
  }
  order: IncidentOrderSummary | null
  documents: IncidentDocumentOption[]
  events: IncidentEventView[]
  evidence: IncidentEvidenceView[]
  /** What the screen should offer. The database decides again on every action. */
  permissions: IncidentPermissions
  me: string
}
