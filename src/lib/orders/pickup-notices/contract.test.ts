// Fase 3 · F3-02B: what the migration and the new code must never do to what already works, and that every code has a text.
import { readdirSync, readFileSync } from 'node:fs'
import { join } from 'node:path'

import { describe, expect, it } from 'vitest'

import { NOTICE_EVENTS, NOTICE_KINDS, NOTICE_REASONS, NOTICE_STATUSES, NOTICE_VIEWS } from './types'

const root = process.cwd()
const read = (path: string) => readFileSync(join(root, path), 'utf8')
const sql = read('supabase/migrations/20270110000000_shalom_pickup_customer_notices.sql')
const code = sql.replace(/--.*$/gm, '')

describe('the migration is additive and keeps the existing messages apart', () => {
  it('writes only into its own tables', () => {
    const written = [...code.matchAll(/\b(?:INSERT INTO|UPDATE|DELETE FROM)\s+public\.([a-z_]+)/g)].map((m) => m[1])
    expect(written.length).toBeGreaterThan(0)
    expect(written.filter((t) => !t.startsWith('shalom_pickup_notice'))).toEqual([])
  })

  it('redefines no existing function and alters no existing table', () => {
    const functions = [...code.matchAll(/CREATE OR REPLACE FUNCTION public\.([a-z_]+)/g)].map((m) => m[1])
    expect(functions.every((f) => f.includes('shalom_pickup_notice'))).toBe(true)
    expect([...code.matchAll(/ALTER TABLE public\.([a-z_]+)/g)].map((m) => m[1]).filter((t) => !t.startsWith('shalom_pickup_notice'))).toEqual([])
  })

  it('everything is off by default and only the backend can call the functions', () => {
    expect(code).toMatch(/enabled BOOLEAN NOT NULL DEFAULT FALSE/)
    expect(code).toMatch(/send_enabled BOOLEAN NOT NULL DEFAULT FALSE/)
    expect(code).toMatch(/decision TEXT NOT NULL DEFAULT 'undecided'/)
    expect(code).not.toMatch(/GRANT EXECUTE[^;]*TO (authenticated|anon)/)
  })

  it('names no Meta template: the account configures it', () => {
    expect(code).not.toMatch(/recordatorio_recojo|pedido_llegada/)
  })
})

describe('the existing senders do not know about the new ledger', () => {
  it('no file of the Shalom tracking or its customer messages refers to it', () => {
    const files = readdirSync(join(root, 'src/lib/orders/shalom')).filter((f) => f.endsWith('.ts'))
    expect(files.filter((f) => read(`src/lib/orders/shalom/${f}`).includes('shalom_pickup_notice'))).toEqual([])
  })
})

describe('texts (es, en)', () => {
  const messages = (locale: string) => JSON.parse(read(`messages/${locale}.json`))
  const leaves = (node: unknown, prefix = ''): string[] =>
    node && typeof node === 'object' ? Object.entries(node).flatMap(([k, v]) => leaves(v, prefix ? `${prefix}.${k}` : k)) : [prefix]
  const es = leaves(messages('es').PickupNotices)

  it('same keys in both, and a text for every code', () => {
    expect(leaves(messages('en').PickupNotices).sort()).toEqual([...es].sort())
    const wanted = [
      ...NOTICE_REASONS.map((r) => `reason.${r}`),
      ...NOTICE_EVENTS.map((e) => `event.${e}`),
      ...NOTICE_STATUSES.map((s) => `status.${s}`),
      ...NOTICE_KINDS.map((k) => `kind.${k}`),
      ...Object.keys(NOTICE_VIEWS).map((v) => `view.${v}`),
    ]
    expect(wanted.filter((k) => !es.includes(k))).toEqual([])
  })

  it('every reason the database can record has a text', () => {
    const literals = [...code.matchAll(/'((?:template|decision|tracking)_[a-z_]+|covered_by_d15_reminder|send_disabled|no_conversation|no_reliable_date|window_passed|guide_changed|shipment_missing|lease_expired_while_sending)'/g)].map((m) => m[1])
      // a key of the history detail, not a reason
      .filter((r) => r !== 'template_body_hash')
    expect(literals.filter((r) => !(NOTICE_REASONS as readonly string[]).includes(r))).toEqual([])
  })
})
