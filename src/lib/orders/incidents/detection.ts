// Client-safe contract of the logistics detection engine (Fase 3 · F3-01B). Mirrors migration 20261209000000_logistics_incident_detection.
// Nothing in the application calls the engine yet: no cron, no route.
import type { IncidentTypeCode } from './types'

/** The only codes a run accepts and an account can enable. The rest wait for a business definition or for data that is not stored. */
export const DETECTION_RULE_CODES = ['AUD-01', 'AUD-03', 'AUD-07', 'AUD-08', 'AUD-14'] as const satisfies readonly IncidentTypeCode[]
export type DetectionRuleCode = (typeof DETECTION_RULE_CODES)[number]

export const DETECTION_REFUSALS = ['disabled', 'detect_from_required', 'rule_disabled', 'source_disabled'] as const
export type DetectionRefusal = (typeof DETECTION_REFUSALS)[number]

export type DetectionRunResult =
  | { ok: true; rule: DetectionRuleCode; created: number; reopened: number; linked: number; cleared: number; has_more: boolean }
  | { ok: false; reason: DetectionRefusal }

// Rules that wait for a business decision (migration 20270105000000_logistics_policy_detection). Prepared, never enabled by default:
// each needs its own criterion and the reference of its approval. A separate runner; the engine above is unchanged.
export const POLICY_RULE_CODES = ['AUD-04', 'AUD-05', 'AUD-06', 'AUD-09', 'AUD-11', 'AUD-13'] as const satisfies readonly IncidentTypeCode[]
export type PolicyRuleCode = (typeof POLICY_RULE_CODES)[number]

export const POLICY_DETECTION_REFUSALS = [...DETECTION_REFUSALS, 'source_unavailable'] as const
