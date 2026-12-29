import { describe, expect, it } from 'vitest'
import { readFileSync, readdirSync } from 'node:fs'
import { resolve } from 'node:path'

import { canViewConfirmedOrders } from '@/lib/orders/confirmed-orders'

// "Derivar a Comercial" adds Comercial to the chat; it must never take the order out of "Pedidos confirmados".
// These are static checks over the LATEST definition of each database function (no database needed).

const dir = resolve(process.cwd(), 'supabase/migrations')
const migrations = readdirSync(dir)
  .filter((f) => f.endsWith('.sql'))
  .sort()
  .map((f) => readFileSync(resolve(dir, f), 'utf8').replace(/--.*$/gm, ''))

function latestBody(name: string): string {
  const header = new RegExp(`create\\s+(or\\s+replace\\s+)?function\\s+(public\\.)?${name}\\s*\\(`, 'gi')
  for (let i = migrations.length - 1; i >= 0; i--) {
    const at = [...migrations[i].matchAll(header)].pop()?.index
    if (at === undefined) continue
    const rest = migrations[i].slice(at)
    const tag = /\bas\s+(\$\w*\$)/i.exec(rest)
    if (!tag) continue
    const start = tag.index + tag[0].length
    return rest.slice(start, rest.indexOf(tag[1], start))
  }
  throw new Error(`function not found: ${name}`)
}

const writes = (sql: string) =>
  [...sql.matchAll(/\b(insert\s+into|delete\s+from|(?<!for\s)update)\s+(?:public\.)?([a-z_]+)/gi)].map(
    (m) => `${m[1].toLowerCase().split(/\s+/)[0]} ${m[2].toLowerCase()}`,
  )

describe('Derivar a Comercial keeps the order in Pedidos confirmados', () => {
  it('writes only the chat routing and its audit event: no order, payment, logistics or list-exclusion row', () => {
    expect(writes(latestBody('derive_conversation_to_commercial'))).toEqual([
      'update conversation_routing',
      'insert conversation_routing_events',
    ])
  })

  it('the chat stage never hides an order: neither the list route nor the Estado filters read it', () => {
    const route = readFileSync(resolve(process.cwd(), 'src/app/api/orders/confirmed/route.ts'), 'utf8')
    expect(route).not.toContain('conversation_routing')
    for (const fn of ['confirmed_orders_by_ui_status', 'inbox_conversation_order_states', 'inbox_conversations_by_order_state']) {
      expect(latestBody(fn), fn).not.toContain('conversation_routing')
    }
  })

  it('visibility of Pedidos confirmados is by operational area, not by routing stage', () => {
    expect(canViewConfirmedOrders('logistics')).toBe(true)
    expect(canViewConfirmedOrders('supervisor')).toBe(true)
    expect(canViewConfirmedOrders('commercial')).toBe(false)
  })
})
