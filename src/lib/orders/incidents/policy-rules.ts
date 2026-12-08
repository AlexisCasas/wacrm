// Server side of the criteria screen (Fase 3 · F3-01B). Reads use the CALLER's client (row-level security); saving and simulating call
// service_role functions with the account and the actor taken from the session. Nothing here switches the periodic runner on.
import type { SupabaseClient } from '@supabase/supabase-js'
import { NextResponse } from 'next/server'

import type { AccountContext } from '@/lib/auth/account'
import { hasMinRole } from '@/lib/auth/roles'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'

import { DETECTION_RULE_CODES, POLICY_RULE_CODES, type DetectionRuleCode, type PolicyRuleCode } from './detection'
import { authorizeIncidents } from './inbox'
import {
  criterionKind,
  POLICY_MAX_HOURS,
  POLICY_REQUIRED_FIELDS,
  POLICY_SIGNALS,
  POLICY_STAGES,
  type PolicyCriterion,
  type PolicyRulesOverview,
  type PolicyRuleView,
  type PolicySimulation,
} from './policy-rules-types'
import { policyRunnerServerEnabled } from './policy-runner'

/** Owner or admin, on top of everything the incidents inbox already requires. */
export async function authorizePolicyRules(): Promise<{ ok: true; ctx: AccountContext } | { ok: false; response: NextResponse }> {
  const auth = await authorizeIncidents()
  if (!auth.ok) return auth
  if (!hasMinRole(auth.ctx.role, 'admin')) return { ok: false, response: NextResponse.json({ error: 'admin_required' }, { status: 403 }) }
  return { ok: true, ctx: auth.ctx }
}

export const isPolicyCode = (value: string): value is PolicyRuleCode => (POLICY_RULE_CODES as readonly string[]).includes(value)

const oneOf = (list: readonly string[], value: unknown) => typeof value === 'string' && list.includes(value)

/** The criterion of THIS rule from a request body. `undefined` = the body is not acceptable; all-null = no criterion yet. */
export function parseCriterion(code: PolicyRuleCode, body: Record<string, unknown>): PolicyCriterion | undefined {
  const empty: PolicyCriterion = { threshold_hours: null, required_from: null, signals: null }
  const kind = criterionKind(code)
  const key = kind === 'hours' ? 'threshold_hours' : kind === 'fields' ? 'required_from' : 'signals'
  // a criterion of another kind of rule is a mistake, not something to drop silently
  if (['threshold_hours', 'required_from', 'signals'].some((k) => k !== key && body[k] != null)) return undefined
  const value = body[key]
  if (value == null) return empty
  if (kind === 'hours') {
    return Number.isInteger(value) && (value as number) >= 1 && (value as number) <= POLICY_MAX_HOURS ? { ...empty, threshold_hours: value as number } : undefined
  }
  if (kind === 'signals') {
    if (!Array.isArray(value) || value.length === 0 || !value.every((s) => oneOf(POLICY_SIGNALS, s))) return undefined
    return { ...empty, signals: [...new Set(value as string[])] }
  }
  if (typeof value !== 'object' || Array.isArray(value)) return undefined
  const entries = Object.entries(value as Record<string, unknown>)
  const valid = entries.length > 0 && entries.every(([field, stage]) =>
    oneOf(POLICY_REQUIRED_FIELDS, field) && oneOf(POLICY_STAGES, stage) && !(stage === 'confirmed' && (field === 'dni' || field === 'shalom_guide')))
  return valid ? { ...empty, required_from: value as Record<string, string> } : undefined
}

const internal = (what: string, code: string | undefined) => {
  console.error(`[policy-rules] ${what} failed:`, code)
  return fail(500, 'internal_error')
}

type RuleRow = PolicyCriterion & { type_code: string; enabled: boolean; approved_by_name: string | null; approval_reference: string | null; updated_at: string }
type StateRow = { type_code: string; last_outcome: string | null; last_started_at: string | null; last_duration_ms: number | null; consecutive_failures: number }

export function ruleStatus(code: PolicyRuleCode, row: RuleRow | undefined): PolicyRuleView['status'] {
  if (!row) return 'pending'
  if (row.enabled) return 'active'
  const kind = criterionKind(code)
  const criterion = kind === 'hours' ? row.threshold_hours : kind === 'fields' ? row.required_from : row.signals
  return criterion != null && row.approved_by_name && row.approval_reference ? 'ready' : 'pending'
}

export async function listPolicyRules(ctx: AccountContext): Promise<ServiceResult<PolicyRulesOverview>> {
  const db: SupabaseClient = ctx.supabase
  const [rules, states, settings, runner, engine] = await Promise.all([
    db.from('logistics_policy_rules').select('type_code, enabled, threshold_hours, required_from, signals, approved_by_name, approval_reference, updated_at').eq('account_id', ctx.accountId),
    db.from('logistics_policy_runner_state').select('type_code, last_outcome, last_started_at, last_duration_ms, consecutive_failures').eq('account_id', ctx.accountId),
    db.from('logistics_incident_settings').select('detect_from').eq('account_id', ctx.accountId).maybeSingle(),
    db.from('logistics_policy_runner_accounts').select('enabled, engine_rules_enabled').eq('account_id', ctx.accountId).maybeSingle(),
    db.from('logistics_incident_rules').select('type_code, enabled').eq('account_id', ctx.accountId),
  ])
  const error = rules.error ?? states.error ?? settings.error ?? runner.error ?? engine.error
  if (error) return internal('list', error.code)
  const byCode = new Map(((rules.data ?? []) as RuleRow[]).map((r) => [r.type_code, r]))
  const runs = new Map(((states.data ?? []) as StateRow[]).map((s) => [s.type_code, s]))
  const engineOn = new Set(((engine.data ?? []) as Array<{ type_code: string; enabled: boolean }>).filter((r) => r.enabled).map((r) => r.type_code))
  const account = runner.data as { enabled?: boolean; engine_rules_enabled?: boolean } | null
  const lastRun = (code: string): PolicyRuleView['last_run'] => {
    const run = runs.get(code)
    return run ? { outcome: run.last_outcome, at: run.last_started_at, duration_ms: run.last_duration_ms, consecutive_failures: run.consecutive_failures } : null
  }
  return {
    ok: true,
    status: 200,
    body: {
      detect_from: (settings.data as { detect_from?: string | null } | null)?.detect_from ?? null,
      runner: { server_enabled: policyRunnerServerEnabled(), account_enabled: account?.enabled === true, engine_enabled: account?.engine_rules_enabled === true },
      engine_rules: DETECTION_RULE_CODES.map((code) => ({ code, enabled: engineOn.has(code), last_run: lastRun(code) })),
      rules: POLICY_RULE_CODES.map((code) => {
        const row = byCode.get(code)
        return {
          code,
          status: ruleStatus(code, row),
          enabled: row?.enabled === true,
          threshold_hours: row?.threshold_hours ?? null,
          required_from: row?.required_from ?? null,
          signals: row?.signals ?? null,
          approved_by_name: row?.approved_by_name ?? null,
          approval_reference: row?.approval_reference ?? null,
          updated_at: row?.updated_at ?? null,
          last_run: lastRun(code),
        }
      }),
    },
  }
}

const TIMESTAMP = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?(Z|[+-]\d{2}:\d{2})$/
const SAVE_KEYS = ['enabled', 'threshold_hours', 'required_from', 'signals', 'approved_by_name', 'approval_reference', 'expected_updated_at']
const SAVE_STATUS: Record<string, number> = { forbidden: 403, stale: 409, approval_required: 422, criterion_invalid: 422, invalid_request: 400 }

export async function savePolicyRule(ctx: AccountContext, admin: SupabaseClient, code: string, body: Record<string, unknown>): Promise<ServiceResult<{ updated_at: string }>> {
  if (!isPolicyCode(code)) return fail(404, 'not_found')
  const text = (v: unknown, max: number) => v == null || (typeof v === 'string' && v.trim().length <= max)
  const expected = body.expected_updated_at ?? null
  if (
    Object.keys(body).some((k) => !SAVE_KEYS.includes(k)) ||
    typeof body.enabled !== 'boolean' ||
    !text(body.approved_by_name, 120) ||
    !text(body.approval_reference, 200) ||
    (expected !== null && (typeof expected !== 'string' || !TIMESTAMP.test(expected)))
  ) return fail(400, 'invalid_request')
  const criterion = parseCriterion(code, body)
  if (!criterion) return fail(422, 'criterion_invalid')
  const { data, error } = await admin.rpc('set_logistics_policy_rule', {
    p_account: ctx.accountId,
    p_actor: ctx.userId,
    p_type: code,
    p_enabled: body.enabled,
    p_hours: criterion.threshold_hours,
    p_required: criterion.required_from,
    p_signals: criterion.signals,
    p_approved_by: (body.approved_by_name as string | null) ?? null,
    p_reference: (body.approval_reference as string | null) ?? null,
    p_expected_updated_at: expected,
  })
  if (error) return internal('save', error.code)
  const result = data as { ok: boolean; reason?: string; updated_at?: string }
  if (!result.ok) return fail(SAVE_STATUS[result.reason ?? ''] ?? 500, result.reason ?? 'internal_error')
  return { ok: true, status: 200, body: { updated_at: result.updated_at! } }
}

export const SIMULATION_SAMPLE = 20
const SIMULATION_TIMEOUT_MS = 25_000

/** What a run would do with a proposed criterion. Writes nothing (the database function is STABLE). */
export async function simulatePolicyRule(ctx: AccountContext, admin: SupabaseClient, code: string, body: Record<string, unknown>): Promise<ServiceResult<PolicySimulation>> {
  if (!isPolicyCode(code)) return fail(404, 'not_found')
  if (Object.keys(body).some((k) => !['threshold_hours', 'required_from', 'signals'].includes(k))) return fail(400, 'invalid_request')
  const criterion = parseCriterion(code, body)
  if (!criterion || Object.values(criterion).every((v) => v === null)) return fail(422, 'criterion_invalid')
  const { data, error } = await admin
    .rpc('simulate_logistics_policy_detection', {
      p_account: ctx.accountId,
      p_type: code,
      p_hours: criterion.threshold_hours,
      p_required: criterion.required_from,
      p_signals: criterion.signals,
      p_sample: SIMULATION_SAMPLE,
    })
    .abortSignal(AbortSignal.timeout(SIMULATION_TIMEOUT_MS))
  return simulationAnswer(ctx, data, error)
}

export const isEngineCode = (value: string): value is DetectionRuleCode => (DETECTION_RULE_CODES as readonly string[]).includes(value)

/** The same for a rule of the detection engine: no criterion to send, nothing written, works with the rule off. */
export async function simulateEngineRule(ctx: AccountContext, admin: SupabaseClient, code: string): Promise<ServiceResult<PolicySimulation>> {
  if (!isEngineCode(code)) return fail(404, 'not_found')
  const { data, error } = await admin
    .rpc('simulate_logistics_engine_detection', { p_account: ctx.accountId, p_type: code, p_sample: SIMULATION_SAMPLE })
    .abortSignal(AbortSignal.timeout(SIMULATION_TIMEOUT_MS))
  return simulationAnswer(ctx, data, error)
}

async function simulationAnswer(ctx: AccountContext, data: unknown, error: { code?: string } | null): Promise<ServiceResult<PolicySimulation>> {
  if (error) return error.code === '57014' ? fail(503, 'simulation_timeout') : internal('simulate', error.code)
  const result = data as PolicySimulation & { ok: boolean; reason?: string }
  if (!result.ok) return fail(422, result.reason ?? 'criterion_invalid')

  const ids = [...new Set(result.sample.map((s) => s.order_id).filter((id): id is string => id !== null))]
  const names = new Map<string, string>()
  if (ids.length) {
    const orders = await ctx.supabase.from('order_confirmations').select('id, customer_name').eq('account_id', ctx.accountId).in('id', ids)
    for (const o of (orders.data ?? []) as Array<{ id: string; customer_name: string }>) names.set(o.id, o.customer_name)
  }
  const { ok: _ok, ...rest } = result
  return { ok: true, status: 200, body: { ...rest, sample: result.sample.map((s) => ({ ...s, customer_name: (s.order_id && names.get(s.order_id)) || null })) } }
}
