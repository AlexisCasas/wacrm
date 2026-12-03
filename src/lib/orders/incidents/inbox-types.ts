// Client-safe shapes of the logistics incidents inbox (Fase 3 · F3-01C). No server import here.
import type { IncidentArea, IncidentEventType, IncidentEvidenceKind, IncidentPriority, IncidentStatus, IncidentSubjectKind, IncidentTypeCode } from './types'

/** Evidence the screen may send. `message` is deliberately left out: a logistics member may not be allowed to read that chat. */
export const INBOX_EVIDENCE_KINDS = ['note', 'order_document', 'payment', 'logistics_event', 'shipment_event'] as const
export type InboxEvidenceKind = (typeof INBOX_EVIDENCE_KINDS)[number]

export const INCIDENT_ACTIONS = ['take', 'assign', 'resolve', 'reopen', 'evidence'] as const
export type IncidentAction = (typeof INCIDENT_ACTIONS)[number]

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
}

export interface IncidentList {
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
