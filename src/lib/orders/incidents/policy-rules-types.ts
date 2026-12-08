// Shapes of the configuration screen of the six rules that wait for a business decision. Safe to import from the browser.
import type { PolicyRuleCode } from './detection'

export const POLICY_REQUIRED_FIELDS = ['dni', 'department', 'order_description', 'shalom_guide'] as const
export const POLICY_STAGES = ['confirmed', 'voucher_validated', 'packing', 'ready_for_dispatch'] as const
export const POLICY_SIGNALS = ['voucher_contradiction', 'shared_guide'] as const
export const POLICY_MAX_HOURS = 2160

export type PolicyCriterionKind = 'hours' | 'fields' | 'signals'
export const criterionKind = (code: PolicyRuleCode): PolicyCriterionKind => (code === 'AUD-04' ? 'fields' : code === 'AUD-13' ? 'signals' : 'hours')

export interface PolicyCriterion {
  threshold_hours: number | null
  required_from: Record<string, string> | null
  signals: string[] | null
}

/** pending = no approved criterion saved; ready = approved and off; active = on. */
export type PolicyRuleStatus = 'pending' | 'ready' | 'active'

export interface PolicyRuleView extends PolicyCriterion {
  code: PolicyRuleCode
  status: PolicyRuleStatus
  enabled: boolean
  approved_by_name: string | null
  approval_reference: string | null
  updated_at: string | null
  last_run: { outcome: string | null; at: string | null; duration_ms: number | null; consecutive_failures: number } | null
}

export interface PolicyRulesOverview {
  rules: PolicyRuleView[]
  detect_from: string | null
  runner: { server_enabled: boolean; account_enabled: boolean }
}

export interface PolicySimulation {
  rule: PolicyRuleCode
  would_create: number
  would_reopen: number
  would_link: number
  would_clear: number
  already_tracked: number
  not_due: number
  before_detect_from: number
  blockers: string[]
  duration_ms: number
  sample: Array<{ order_id: string; customer_name: string | null; cause_key: string; outcome: string; due_at: string; note: string | null }>
}
