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
