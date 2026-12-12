import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join } from 'node:path'

import { describe, expect, it } from 'vitest'

import { CANDIDATE_BLOCKERS, CANDIDATE_REASONS, CANDIDATE_STATUSES, SUPERSEDED_REASONS } from '@/lib/orders/recovery-candidates/types'

// Static guards of F3-UI-02: the catalogue is complete in es and en, and the screen, routes and service can only READ, apart from a dismissal that no
// area is authorised to make. Behaviour is proven by routes.test.ts, the component tests and supabase/ci/recovery-candidates-ui-test.sql.

const root = process.cwd()
const read = (path: string) => readFileSync(join(root, path), 'utf8')
const messages = (locale: string) => JSON.parse(read(`messages/${locale}.json`))
const leaves = (node: unknown, prefix = ''): string[] =>
  node && typeof node === 'object' ? Object.entries(node).flatMap(([k, v]) => leaves(v, prefix ? `${prefix}.${k}` : k)) : [prefix]
const stripComments = (code: string) => code.replace(/\/\*[\s\S]*?\*\//g, '').replace(/^[ \t]*\/\/.*$/gm, '').replace(/\s\/\/ .*$/gm, '')

const DIR = 'src/components/orders/recovery-candidates'
const SERVICE = 'src/lib/orders/recovery-candidates/service.ts'
const ROUTES = {
  list: 'src/app/api/orders/recovery-candidates/route.ts',
  detail: 'src/app/api/orders/recovery-candidates/[id]/route.ts',
  dismiss: 'src/app/api/orders/recovery-candidates/[id]/dismiss/route.ts',
}

describe('RecoveryCandidates catalogue (es, en; ko has no order screens)', () => {
  const es = leaves(messages('es').RecoveryCandidates)

  it('es and en have exactly the same keys, and the header and link labels exist', () => {
    expect(leaves(messages('en').RecoveryCandidates).sort()).toEqual([...es].sort())
    for (const locale of ['es', 'en']) {
      expect(messages(locale).Header.recoveryCandidates).toBeTruthy()
      expect(messages(locale).LogisticsIncidents.recoveryCandidatesLink).toBeTruthy()
    }
  })

  it('has every static key and every code-derived key the screen uses, and nothing is left over', () => {
    const used = new Set<string>()
    for (const file of ['recovery-candidates-workspace.tsx', 'candidate-drawer.tsx']) {
      const source = read(`${DIR}/${file}`)
      for (const m of source.matchAll(/\bt\(\s*"([A-Za-z0-9_.]+)"/g)) used.add(m[1])
      for (const m of source.matchAll(/"(col[A-Za-z]+)"/g)) used.add(m[1])
    }
    // t(state) of the two blocked states; the evidence rows are named by their own key
    for (const k of ['disabled', 'forbidden', 'arrivalDate', 'dateBasis', 'enteredSource', 'dueDate', 'daysSinceArrival', 'requestSituation', 'requestCreatedAt']) used.add(k)
    const derived: Array<[string, readonly string[]]> = [
      ['status', CANDIDATE_STATUSES],
      ['reason', CANDIDATE_REASONS],
      ['location', ['at_destination', 'in_transit']],
      ['blocker', CANDIDATE_BLOCKERS],
      ['superseded', SUPERSEDED_REASONS],
      ['situation', ['voucher', 'packed', 'in_transit', 'at_destination']],
      ['role', ['logistics', 'supervisor', 'commercial', 'none']],
      ['logistics', ['pending_voucher', 'voucher_validated', 'packing', 'ready_for_dispatch']],
      ['shipment', ['registered', 'at_origin', 'in_transit', 'at_destination', 'delivered']],
      ['tracking', ['active', 'requires_attention', 'stopped', 'delivered']],
      ['pickup', ['none', 'waiting_pickup', 'alerted_15d', 'abandoned', 'completed']],
      ['dismissBlocked', ['not_authorized', 'not_identified']],
      ['history', ['identified', 'dismissed', 'dismissedAnonymous', 'superseded']],
      ['errors', ['dismiss_not_authorized', 'not_found', 'not_identified', 'reason_required', 'reason_too_long', 'feature_disabled', 'forbidden', 'operational_role_required', 'invalid_request', 'rate_limited', 'cross_origin_refused', 'network', 'generic']],
    ]
    for (const [group, values] of derived) for (const v of values) used.add(`${group}.${v}`)
    for (const key of used) expect(es, `missing ${key}`).toContain(key)
    for (const key of es) expect(used.has(key), `unused ${key}`).toBe(true)
  })

  it('every dismissal refusal the server can answer has a message in both languages', () => {
    for (const locale of ['es', 'en']) for (const k of ['dismiss_not_authorized', 'not_identified', 'not_found']) expect(messages(locale).RecoveryCandidates.errors[k]).toBeTruthy()
  })
})

describe('what the screen, the routes and the service can do', () => {
  const service = stripComments(read(SERVICE))

  it('the service calls two functions only (the dismissal and a read-only blockers function), and never inserts, updates or deletes a table', () => {
    expect([...service.matchAll(/\.rpc\(\s*'([a-z_]+)'/g)].map((m) => m[1]).sort()).toEqual(['dismiss_recovery_candidate', 'recovery_candidate_blockers'])
    expect(service).not.toMatch(/\.(insert|update|upsert|delete)\(/)
    expect(service).not.toMatch(/admin\.from\(/)
  })

  it('the service READS only these tables, with the caller\'s client', () => {
    const tables = new Set([...service.matchAll(/(?:\.from|own)\(\s*'([a-z_]+)'/g)].map((m) => m[1]))
    expect([...tables].sort()).toEqual([
      'late_cancellation_requests',
      'order_confirmations',
      'order_documents',
      'order_logistics',
      'order_shipments',
      'profiles',
      'recovery_candidate_settings',
      'recovery_candidates',
    ])
    expect(service).not.toMatch(/order_payments|order_financials|cancel_order_confirmation|stop_order_shipment|confirm_order_payment|order_template|mark_order_delivered|messages|conversations/)
  })

  it('identification is reached from one server file only, and no script or cron reaches the F3-04A functions', () => {
    const all = (dir: string): string[] => {
      return readdirSync(join(root, dir)).flatMap((f) => (statSync(join(root, dir, f)).isDirectory() ? all(`${dir}/${f}`) : [`${dir}/${f}`]))
    }
    const callers = [...all('src'), ...all('scripts')]
      .filter((f) => /\.(ts|tsx|js|cjs|mjs|sh)$/.test(f) && !/\.(test|spec)\.(ts|tsx)$/.test(f))
      .filter((f) => /identify_recovery_candidates|recovery_candidates_add/.test(stripComments(read(f))))
    expect(callers).toEqual(['src/lib/orders/recovery-candidates/identify.ts'])
    const route = stripComments(read('src/app/api/orders/recovery-candidates/identify/route.ts'))
    expect(route).not.toMatch(/export async function GET/)
    expect(route.indexOf('refuseCrossOrigin(request)')).toBeLessThan(route.indexOf('authorizeRecovery()'))
    const scripts = all('scripts').filter((f) => /dismiss_recovery_candidate|recovery_candidate_blockers/.test(read(f)))
    expect(scripts).toEqual([])
  })

  it('the dismissal is locked twice: logistics and supervisor only, and a deployment variable that is off by default', () => {
    expect(service).toMatch(/export const DISMISS_AUTHORIZED_AREAS: readonly OperationalArea\[\] = \['logistics', 'supervisor'\]/)
    expect(service).toMatch(/env\[DISMISS_VARIABLE\]\?\.trim\(\) === 'true' && DISMISS_AUTHORIZED_AREAS\.includes\(area\)/)
    // the refusal is the first thing the dismissal does
    const body = service.slice(service.indexOf('export async function dismissCandidate'))
    expect(body.indexOf('dismissAuthorized(area, env)')).toBeGreaterThan(-1)
    expect(body.indexOf('dismissAuthorized(area, env)')).toBeLessThan(body.indexOf('.from('))
    expect(body.indexOf('dismissAuthorized(area, env)')).toBeLessThan(body.indexOf('.rpc('))
  })

  it('only the detail and the dismissal routes reach the service role, the dismissal after the same-origin check, and the account and actor come from the session', () => {
    const [list, detail, dismiss] = [ROUTES.list, ROUTES.detail, ROUTES.dismiss].map((p) => stripComments(read(p)))
    expect(list).not.toMatch(/supabaseAdmin|POST/)
    expect(detail).not.toMatch(/POST/)
    expect(dismiss.indexOf('refuseCrossOrigin(request)')).toBeGreaterThan(-1)
    expect(dismiss.indexOf('refuseCrossOrigin(request)')).toBeLessThan(dismiss.indexOf('authorizeRecovery()'))
    expect(service).toMatch(/p_account: ctx\.accountId/)
    expect(service).toMatch(/p_actor: ctx\.userId/)
    expect(service).not.toMatch(/body\.(account|actor|p_account|p_actor|user)/)
  })

  it('the client imports only types and constants from the server library, never the service or the service role', () => {
    for (const file of ['recovery-candidates-workspace.tsx', 'candidate-drawer.tsx']) {
      const code = stripComments(read(`${DIR}/${file}`))
      expect(code).not.toMatch(/recovery-candidates\/service|supabaseAdmin|service_role|createClient|@supabase/)
      for (const m of code.matchAll(/from "(@\/lib\/[^"]+)"/g)) expect(m[1]).toBe('@/lib/orders/recovery-candidates/types')
    }
  })

  it('the client calls only the two read endpoints and the dismissal, the latter with POST', () => {
    const code = ['recovery-candidates-workspace.tsx', 'candidate-drawer.tsx'].map((f) => stripComments(read(`${DIR}/${f}`))).join('\n')
    const urls = [...code.matchAll(/fetch\(\s*`([^`?]+)/g)].map((m) => m[1].replace(/\$\{[^}]+\}/g, ':id'))
    expect(new Set(urls)).toEqual(new Set(['/api/orders/recovery-candidates', '/api/orders/recovery-candidates/:id', '/api/orders/recovery-candidates/:id/dismiss']))
    expect([...code.matchAll(/method:\s*"([A-Z]+)"/g)].map((m) => m[1])).toEqual(['POST'])
  })
})
