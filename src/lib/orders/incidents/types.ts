// Client-safe contract of the logistics incidents (Fase 3 · F3-01A). Mirrors migration 20261208000000_logistics_incidents, which is the only
// authority: permissions, transitions and idempotency are enforced in the database. contract.test.ts keeps these lists equal to the SQL.
//
// An incident is a FOURTH axis: it never replaces the commercial, financial or logistics state of an order (see order-state.ts).

export const INCIDENT_TYPE_CODES = [
  'AUD-01', 'AUD-02', 'AUD-03', 'AUD-04', 'AUD-05', 'AUD-06', 'AUD-07',
  'AUD-08', 'AUD-09', 'AUD-10', 'AUD-11', 'AUD-12', 'AUD-13', 'AUD-14',
] as const
export type IncidentTypeCode = (typeof INCIDENT_TYPE_CODES)[number]

export const INCIDENT_STATUSES = ['detected', 'in_progress', 'resolved'] as const
export type IncidentStatus = (typeof INCIDENT_STATUSES)[number]

export const INCIDENT_PRIORITIES = ['low', 'medium', 'high'] as const
export type IncidentPriority = (typeof INCIDENT_PRIORITIES)[number]

export const INCIDENT_AREAS = ['commercial', 'logistics', 'supervisor'] as const
export type IncidentArea = (typeof INCIDENT_AREAS)[number]

export const INCIDENT_SUBJECT_KINDS = ['order', 'document'] as const
export type IncidentSubjectKind = (typeof INCIDENT_SUBJECT_KINDS)[number]

export const INCIDENT_EVENT_TYPES = ['created', 'assigned', 'reassigned', 'resolved', 'reopened', 'evidence_added'] as const
export type IncidentEventType = (typeof INCIDENT_EVENT_TYPES)[number]

export const INCIDENT_EVIDENCE_KINDS = ['note', 'order_document', 'message', 'logistics_event', 'shipment_event', 'payment'] as const
export type IncidentEvidenceKind = (typeof INCIDENT_EVIDENCE_KINDS)[number]

export type IncidentEvidenceInput =
  | { kind: 'note'; note: string }
  | { kind: Exclude<IncidentEvidenceKind, 'note'>; ref_id: string; note?: string }

/** Business refusals: nothing changed. Authorization and shape errors are raised by the database instead (42501 / 22023). */
export const INCIDENT_REFUSALS = [
  'stale_version', 'resolved', 'supervisor_required', 'invalid_assignee', 'not_in_progress', 'not_resolved', 'active_duplicate',
] as const
export type IncidentRefusal = (typeof INCIDENT_REFUSALS)[number]

export type IncidentRpcResult =
  | {
      ok: true
      incident_id: string
      status: IncidentStatus
      row_version: number
      changed: boolean
      /** Only create_logistics_incident and replays report it. */
      created?: boolean
      /** The request_key had already been accepted: nothing was written this time. */
      replayed?: boolean
    }
  | { ok: false; reason: IncidentRefusal; row_version: number; incident_id?: string }
