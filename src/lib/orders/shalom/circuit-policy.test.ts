import { describe, expect, it } from 'vitest'
import { classifyResponse } from './classify'
import { minimizeErrorBody, parseRetryAfter } from './http-provider'
import { circuitBudget, finishCircuitBatch, initialCircuit, observeCircuit, outcomeForCircuit } from './circuit-policy'

const NOW = Date.parse('2026-12-03T15:00:00Z')
const REQUEST_ID = '01M8VZRJR51HT8W2PET74FY106'
describe('H2 provider and circuit policy', () => {
  it('503 explicit provider saturation is distinct from ordinary 503', () => {
    const c = classifyResponse({ httpStatus: 503, body: { error: { code: 'shalom_rate_limited', request_id: REQUEST_ID } }, retryAfterSeconds: 10 })
    expect(c).toMatchObject({ outcome: 'rate_limited', providerCode: 'shalom_rate_limited', requestId: REQUEST_ID, retryAfterSeconds: 10 })
    expect(outcomeForCircuit(c)).toBe('rate')
    expect(outcomeForCircuit(classifyResponse({ httpStatus: 503, body: { error: { code: 'not_found' } } }))).toBe('outage')
  })
  it('retains only allowlisted diagnostic fields', () => {
    expect(minimizeErrorBody({ error: { code: 'upstream_unavailable', request_id: REQUEST_ID, message: 'secret' } })).toEqual({ error: { code: 'upstream_unavailable', request_id: REQUEST_ID } })
    expect(minimizeErrorBody({ error: { code: 'private data', request_id: 'email@example.invalid' } })).toBeNull()
  })
  it('opens after three systemic failures and probes exactly once', () => {
    let s = initialCircuit()
    for (let i = 0; i < 2; i++) s = observeCircuit(s, 'outage', NOW)
    expect(circuitBudget(s, NOW, 10)).toBe(10)
    s = observeCircuit(s, 'outage', NOW)
    expect(s.nextProbeAt).toBe(NOW + 300000)
    expect(circuitBudget(s, NOW, 10)).toBe(0)
    expect(circuitBudget(s, NOW + 300000, 10)).toBe(1)
  })
  it('rate and auth pause immediately, respect longer Retry-After, and use separate rate escalation', () => {
    const r = observeCircuit(initialCircuit(), 'rate', NOW, 10)
    expect(r.nextProbeAt).toBe(NOW + 60000)
    const again = observeCircuit(r, 'rate', NOW + 60000, 1800)
    expect(again.nextProbeAt).toBe(NOW + 60000 + 1800000)
    expect(observeCircuit(initialCircuit(), 'auth', NOW, 7200).nextProbeAt).toBe(NOW + 7200000)
    expect(observeCircuit(initialCircuit(), 'outage', NOW, 1800).nextProbeAt).toBe(NOW + 1800000)
  })
  it('does not truncate a large header into an earlier retry', () => {
    expect(parseRetryAfter('1234567')).toBe(1234567)
    const s = observeCircuit(initialCircuit(), 'rate', NOW, parseRetryAfter('9999999999999999999999'))
    expect(s.mode).toBe('blocked')
    expect(circuitBudget(s, NOW + 100000000, 10)).toBe(0)
  })
  it('only fully persisted successful cron batches promote 1/3/5/10 recovery', () => {
    const open = observeCircuit(initialCircuit(), 'rate', NOW)
    const good = observeCircuit(open, 'success', NOW + 60000)
    expect(finishCircuitBatch(good, open, 1, 1, 1, true).mode).toBe('open')
    let s = finishCircuitBatch(good, open, 1, 1, 1)
    expect(circuitBudget(s, NOW, 10)).toBe(3)
    expect(finishCircuitBatch(s, s, 3, 2, 2)).toEqual(s)
    for (const n of [3, 5, 10]) {
      expect(circuitBudget(s, NOW, 10)).toBe(n)
      s = finishCircuitBatch(observeCircuit(s, 'success', NOW), s, n, n, n)
    }
    expect(s).toEqual(initialCircuit())
  })
  it('a neutral result cannot reopen normal service; infrastructure failure closes admission', () => {
    const s = observeCircuit(initialCircuit(), 'rate', NOW)
    const neutral = observeCircuit(s, 'neutral', NOW + 60000)
    expect(neutral.mode).toBe('open')
    expect(neutral.nextProbeAt).toBe(NOW + 120000)
    expect(neutral.level).toBe(s.level)
    expect(circuitBudget(neutral, NOW + 60000, 10)).toBe(0)
    expect(circuitBudget(neutral, NOW + 120000, 10)).toBe(1)
    expect(observeCircuit(initialCircuit(), 'infrastructure', NOW).mode).toBe('open')
    expect(circuitBudget({ ...initialCircuit(), mode: 'recovery', recoveryStage: 2 }, NOW, 5)).toBe(5)
  })
})
