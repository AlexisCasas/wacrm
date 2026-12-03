import type { SupabaseClient } from '@supabase/supabase-js'
import type { Classified } from '@/lib/orders/shalom/classify'
import type { CircuitState } from '@/lib/orders/shalom/circuit-policy'
import { safeProviderCode, safeRequestId } from '@/lib/orders/shalom/provider-diagnostics'

export type CircuitDenial = 'busy' | 'circuit_paused' | 'blocked' | 'infrastructure' | 'time_budget'
export interface CircuitLease { token: string; budget: number; state: CircuitState }
export type CircuitAdmission = { ok: true; lease: CircuitLease } | { ok: false; reason: CircuitDenial }
const validState = (s: unknown): s is CircuitState => {
  if (!s || typeof s !== 'object') return false
  const x = s as CircuitState
  return ['normal','open','recovery','blocked'].includes(x.mode) &&
    Number.isInteger(x.failures) && x.failures >= 0 && x.failures <= 3 &&
    Number.isInteger(x.level) && x.level >= 0 && x.level <= 5 &&
    Number.isInteger(x.recoveryStage) && x.recoveryStage >= 0 && x.recoveryStage <= 2 &&
    (x.mode === 'open' ? Number.isSafeInteger(x.nextProbeAt) && (x.nextProbeAt ?? -1) >= 0 && (x.nextProbeAt ?? Infinity) <= 253402300799999 : x.nextProbeAt === null) &&
    (x.mode === 'normal' ? x.reason === null && x.level === 0 : ['outage','rate','auth','infrastructure'].includes(x.reason ?? '') && x.level >= 1) &&
    (x.mode === 'recovery' || x.recoveryStage === 0)
}
export async function acquireCircuit(admin: SupabaseClient, now: Date, limit: number, manual: boolean): Promise<CircuitAdmission> {
  const { data, error } = await admin.rpc('acquire_shalom_provider_circuit', { p_now_ms: now.getTime(), p_limit: limit, p_lease_seconds: 150, p_manual: manual })
  if (error || !data || typeof data !== 'object') return { ok: false, reason: 'infrastructure' }
  const d = data as { ok?: unknown; reason?: unknown; token?: unknown; budget?: unknown; state?: unknown }
  if (d.ok === false && (d.reason === 'busy' || d.reason === 'circuit_paused' || d.reason === 'blocked')) return { ok: false, reason: d.reason }
  if (d.ok !== true || typeof d.token !== 'string' || !/^[0-9a-f-]{36}$/i.test(d.token) || typeof d.budget !== 'number' || !Number.isInteger(d.budget) || d.budget < 1 || d.budget > limit || !validState(d.state)) return { ok: false, reason: 'infrastructure' }
  return { ok: true, lease: { token: d.token, budget: d.budget, state: d.state } }
}
export async function reserveCircuitAttempt(admin: SupabaseClient, lease: CircuitLease, requiredMs: number): Promise<boolean> {
  const { data, error } = await admin.rpc('reserve_shalom_provider_attempt', { p_token: lease.token, p_required_ms: requiredMs })
  return !error && data === true
}
export async function saveCircuit(admin: SupabaseClient, lease: CircuitLease, state: CircuitState, release: boolean, diagnostic?: Classified): Promise<boolean> {
  if (!validState(state)) return false
  const { data, error } = await admin.rpc('save_shalom_provider_circuit', {
    p_token: lease.token, p_state: state, p_release: release, p_diagnostic: diagnostic !== undefined,
    p_http_status: diagnostic?.httpStatus ?? null, p_provider_code: safeProviderCode(diagnostic?.providerCode), p_request_id: safeRequestId(diagnostic?.requestId),
  })
  return !error && data === true
}

// The route has a 130s HTTP timeout. Reserve at least 20s for DB-only work and reporting,
// and 5s per admitted query for its writes. Incompatible production config fails closed.
export function protectedBatchLimit(batchSize: number, timeoutMs: number, leaseSeconds: number): number {
  if (![batchSize, timeoutMs, leaseSeconds].every(Number.isSafeInteger) || batchSize < 1 || timeoutMs < 1 || leaseSeconds < 30) return 0
  const budget = Math.min(110000, (leaseSeconds - 15) * 1000)
  return Math.max(0, Math.min(50, batchSize, Math.floor(budget / (timeoutMs + 5000))))
}
