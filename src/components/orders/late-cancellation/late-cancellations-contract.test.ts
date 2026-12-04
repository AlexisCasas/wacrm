import { readFileSync } from 'node:fs'
import { join } from 'node:path'

import { describe, expect, it } from 'vitest'

import { LATE_REFUSALS, LATE_SITUATIONS } from '@/lib/orders/late-cancellation/types'

// Static guards of F3-UI-01: the catalogue is complete in es and en, and the screen / routes / service can do ONE write and nothing else.
// The behaviour is proven by routes.test.ts, the component tests and supabase/ci/late-cancellation-ui-test.sql.

const root = process.cwd()
const read = (path: string) => readFileSync(join(root, path), 'utf8')
const messages = (locale: string) => JSON.parse(read(`messages/${locale}.json`))
const leaves = (node: unknown, prefix = ''): string[] =>
  node && typeof node === 'object' ? Object.entries(node).flatMap(([k, v]) => leaves(v, prefix ? `${prefix}.${k}` : k)) : [prefix]
const stripComments = (code: string) => code.replace(/\/\*[\s\S]*?\*\//g, '').replace(/^[ \t]*\/\/.*$/gm, '').replace(/\s\/\/ .*$/gm, '')

const COMPONENT = 'src/components/orders/late-cancellation/late-cancellations-workspace.tsx'
const SERVICE = 'src/lib/orders/late-cancellation/service.ts'
const ROUTES = ['src/app/api/orders/late-cancellations/route.ts', 'src/app/api/orders/late-cancellations/orders/route.ts']

describe('LateCancellations catalogue (es, en; ko has no order screens)', () => {
  const es = leaves(messages('es').LateCancellations)

  it('es and en have exactly the same keys, and the menu, header and link labels exist', () => {
    expect(leaves(messages('en').LateCancellations).sort()).toEqual([...es].sort())
    for (const locale of ['es', 'en']) {
      expect(messages(locale).Header.lateCancellations).toBeTruthy()
      expect(messages(locale).LogisticsIncidents.lateCancellationsLink).toBeTruthy()
    }
  })

  it('has every static key and every code-derived key the screen uses', () => {
    const source = read(COMPONENT)
    const used = new Set<string>()
    for (const m of source.matchAll(/\bt\(\s*"([A-Za-z0-9_.]+)"/g)) used.add(m[1])
    for (const m of source.matchAll(/"((?:col|list)[A-Za-z]+)"/g)) used.add(m[1])
    // t(state) of the two blocked states
    for (const k of ['disabled', 'forbidden']) used.add(k)
    const derived: Array<[string, readonly string[]]> = [
      ['situation', LATE_SITUATIONS],
      ['eligibility', [...LATE_SITUATIONS, ...LATE_REFUSALS, 'already_open']],
      ['incidentStatus', ['detected', 'in_progress', 'resolved']],
      ['role', ['logistics', 'supervisor', 'commercial', 'none']],
      ['logistics', ['pending_voucher', 'voucher_validated', 'packing', 'ready_for_dispatch']],
      ['shipment', ['registered', 'at_origin', 'in_transit', 'at_destination', 'delivered']],
      ['tracking', ['active', 'requires_attention', 'stopped', 'delivered']],
      ['pickup', ['none', 'waiting_pickup', 'alerted_15d', 'abandoned', 'completed']],
      [
        'errors',
        [
          ...LATE_REFUSALS,
          'feature_disabled',
          'forbidden',
          'operational_role_required',
          'not_found',
          'invalid_order',
          'reason_required',
          'reason_too_long',
          'invalid_request_key',
          'invalid_request',
          'request_key_conflict',
          'rate_limited',
          'cross_origin_refused',
          'network',
          'generic',
        ],
      ],
    ]
    for (const [group, values] of derived) for (const v of values) used.add(`${group}.${v}`)
    expect(used.size).toBeGreaterThan(50)
    for (const key of used) expect(es, `missing ${key}`).toContain(key)
    // nothing in the catalogue is left over
    for (const key of es) expect(used.has(key) || /^(situation|eligibility|incidentStatus|role|logistics|shipment|tracking|pickup|errors)\./.test(key), `unused ${key}`).toBe(true)
  })

  it('every refusal the database can answer has its own message in both languages', () => {
    for (const locale of ['es', 'en']) {
      const errors = messages(locale).LateCancellations.errors
      for (const reason of LATE_REFUSALS) expect(errors[reason], `${locale} ${reason}`).toBeTruthy()
    }
  })
})

describe('what the screen, the routes and the service can do', () => {
  const service = stripComments(read(SERVICE))
  const component = stripComments(read(COMPONENT))

  it('the service writes through ONE function, request_late_cancellation, and never inserts, updates or deletes a table', () => {
    expect([...service.matchAll(/\.rpc\(\s*'([a-z_]+)'/g)].map((m) => m[1])).toEqual(['request_late_cancellation'])
    expect(service).not.toMatch(/\.(insert|update|upsert|delete)\(/)
  })

  it('the service READS only these tables (never payments, documents content, messages, conversations or candidates) and calls no other function', () => {
    const tables = new Set([...service.matchAll(/(?:\.from|base)\(\s*'([a-z_]+)'/g)].map((m) => m[1]))
    expect([...tables].sort()).toEqual([
      'late_cancellation_requests',
      'late_cancellation_settings',
      'logistics_incidents',
      'order_cancellations',
      'order_confirmations',
      'order_documents',
      'order_finalizations',
      'order_logistics',
      'order_manual_deliveries',
      'order_shipments',
    ])
    expect(service).not.toMatch(/cancel_order_confirmation|stop_order_shipment|confirm_order_payment|void_order_payment|correct_order_payment|mark_order_delivered|order_template/)
  })

  it('only the POST route can reach the service role, after the same-origin check, and the account and actor come from the session', () => {
    const [list, orders] = ROUTES.map((p) => stripComments(read(p)))
    // the order search uses the service role for ONE read (order_finalizations, service-role only) and never calls a function
    expect(orders).not.toMatch(/rpc\(/)
    expect([...service.matchAll(/admin\.from\(\s*'([a-z_]+)'/g)].map((m) => m[1])).toEqual(['order_finalizations'])
    expect(list).toMatch(/supabaseAdmin/)
    expect(list.indexOf('refuseCrossOrigin(request)')).toBeGreaterThan(list.indexOf('export async function POST'))
    expect(list.indexOf('refuseCrossOrigin(request)')).toBeLessThan(list.indexOf('authorizeLateCancellations()', list.indexOf('export async function POST')))
    expect(list.slice(0, list.indexOf('export async function POST'))).not.toMatch(/supabaseAdmin\(\)/)
    expect(service).toMatch(/p_account: ctx\.accountId/)
    expect(service).toMatch(/p_actor: ctx\.userId/)
    expect(service).not.toMatch(/body\.(account|actor|p_account|p_actor|user)/)
  })

  it('the client component imports only types and constants from the server library, never the service or the service role', () => {
    expect(component).not.toMatch(/late-cancellation\/service|supabaseAdmin|service_role|createClient|@supabase/)
    expect([...component.matchAll(/from "(@\/lib\/[^"]+)"/g)].map((m) => m[1])).toEqual(['@/lib/orders/late-cancellation/types'])
  })

  it('the client component calls only the two screen endpoints, one of them with POST', () => {
    const urls = [...component.matchAll(/fetch\(\s*[`"]([^`"?$]+)/g)].map((m) => m[1])
    expect(new Set(urls)).toEqual(new Set(['/api/orders/late-cancellations', '/api/orders/late-cancellations/orders']))
    expect([...component.matchAll(/method:\s*"([A-Z]+)"/g)].map((m) => m[1])).toEqual(['POST'])
  })

  it('there is no approval, cancellation, refund or message control in the screen text', () => {
    for (const locale of ['es', 'en']) {
      const labels = leaves(messages(locale).LateCancellations)
      const text = JSON.stringify(messages(locale).LateCancellations)
      expect(labels.some((k) => /^(approve|reject|refund|cancelNow|resell|reserve|notify)/.test(k))).toBe(false)
      expect(text).not.toMatch(/\b(aprobar|rechazar|devolver|reservar|revender|approve|reject|refund|reserve|resell)\b/i)
    }
  })
})
