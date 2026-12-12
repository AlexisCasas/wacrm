import { readFileSync } from 'node:fs'
import { join } from 'node:path'

import { describe, expect, it } from 'vitest'

import { INCIDENT_ACTIONS, INBOX_EVIDENCE_KINDS } from '@/lib/orders/incidents/inbox-types'
import {
  INCIDENT_AREAS,
  INCIDENT_EVENT_TYPES,
  INCIDENT_EVIDENCE_KINDS,
  INCIDENT_PRIORITIES,
  INCIDENT_REFUSALS,
  INCIDENT_STATUSES,
} from '@/lib/orders/incidents/types'

const root = process.cwd()
const messages = (locale: string) => JSON.parse(readFileSync(join(root, 'messages', `${locale}.json`), 'utf8'))
const leaves = (node: unknown, prefix = ''): string[] =>
  node && typeof node === 'object' ? Object.entries(node).flatMap(([k, v]) => leaves(v, prefix ? `${prefix}.${k}` : k)) : [prefix]

describe('LogisticsIncidents catalogue (es, en; ko has no order screens)', () => {
  const es = leaves(messages('es').LogisticsIncidents)

  it('es and en have exactly the same keys, and the menu and header labels exist', () => {
    expect(leaves(messages('en').LogisticsIncidents).sort()).toEqual([...es].sort())
    for (const locale of ['es', 'en']) {
      expect(messages(locale).Sidebar.logisticsAudit).toBeTruthy()
      expect(messages(locale).Header.logisticsAudit).toBeTruthy()
    }
  })

  it('has every static and every code-derived key the screen uses', () => {
    const used = new Set<string>()
    for (const file of ['incidents-workspace.tsx', 'incident-drawer.tsx']) {
      const source = readFileSync(join(root, 'src/components/orders/incidents', file), 'utf8')
      for (const m of source.matchAll(/\bt\(\s*"([A-Za-z0-9_.]+)"/g)) used.add(m[1])
      for (const m of source.matchAll(/"(col[A-Za-z]+)"/g)) used.add(m[1])
    }
    const derived: Array<[string, readonly string[]]> = [
      ['status', INCIDENT_STATUSES],
      ['priority', INCIDENT_PRIORITIES],
      ['area', INCIDENT_AREAS],
      ['event', INCIDENT_EVENT_TYPES],
      ['evidenceKind', INCIDENT_EVIDENCE_KINDS],
      ['evidenceKind', INBOX_EVIDENCE_KINDS],
      ['done', INCIDENT_ACTIONS],
      ['trigger', ['new_instance', 'returned']],
      ['documentKind', ['voucher', 'evidence']],
      ['errors', [...INCIDENT_REFUSALS, 'network', 'generic', 'forbidden', 'feature_disabled']],
    ]
    for (const [group, values] of derived) for (const value of values) used.add(`${group}.${value}`)
    for (const k of ['resolutionLabel', 'reasonLabel', 'evidenceNote', 'evidenceNoteOptional', 'disabled', 'forbidden', 'resolve', 'reopen', 'addEvidence']) used.add(k)
    expect([...used].filter((k) => !es.includes(k))).toEqual([])
  })
})
