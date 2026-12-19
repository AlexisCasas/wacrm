// The three hand-corrected sheet rows against the snapshot that the historical script builds. Needs a DISPOSABLE local database with all
// migrations applied (QA_SNAPSHOT_DB = loopback URL; CI: Migrations workflow). The fixture runs the real release script twice and rolls back.
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import type { SupabaseClient } from '@supabase/supabase-js'
import { beforeAll, describe, expect, it } from 'vitest'
import { FakeSheet } from './fake-sheet'
import { compareRow, limaSerial, projectOrder, rowFingerprint, type Cell, type ItemInput, type OrderInput } from './layout'
import { reconcileAccount } from './reconcile'
import { soldAs, type SheetSnapshot } from './snapshot'

const DB = process.env.QA_SNAPSHOT_DB ?? ''
type Row = Record<string, unknown>
interface Fixture {
  account: string
  order_confirmations: (OrderInput & { delivery_status: string })[]
  order_confirmation_items: (ItemInput & { order_id: string })[]
  order_sheet_snapshots: SheetSnapshot[]
  order_sheet_exports: Row[]
}

// The read side of the Supabase client that reconcileAccount uses, over the rows the database returned.
function reader(tables: Record<string, Row[]>): SupabaseClient {
  return {
    from(table: string) {
      let rows = tables[table]
      if (!rows) throw new Error(`unexpected table ${table}`)
      const q = {
        select: () => q,
        order: () => q,
        eq: (column: string, value: unknown) => { rows = rows.filter((r) => r[column] === value); return q },
        range: async (from: number, to: number) => ({ data: rows.slice(from, to + 1), error: null }),
        maybeSingle: async () => ({ data: rows[0] ?? null, error: null }),
        single: async () => ({ data: rows[0] ?? null, error: null }),
      }
      return q
    },
  } as unknown as SupabaseClient
}

// What the sheet holds after the manual correction, written out column by column (A..AA), not derived from the projection.
const SHEET = [
  { id: '99c21ab6-cd91-4b9f-a4b8-83a3e0575029', at: '2026-12-16T16:31:07Z', name: 'Nombre Editado A', dni: '00000001', total: 180 },
  { id: 'e5e68cc7-8212-41a2-9ddc-5bffe77367d2', at: '2026-12-16T16:33:08Z', name: 'Nombre Editado B', dni: '00000002', total: 250 },
  { id: 'b5aac0f9-2b13-4480-ae71-7c4f71f5cebb', at: '2026-12-16T16:37:07Z', name: 'Nombre Editado C', dni: '00000003', total: 170 },
]
function sheetRow(account: string, status: string, r: (typeof SHEET)[number]): Cell[] {
  const when = limaSerial(r.at)
  const commercial: Cell[] = [when.date, when.dateTime, r.name, r.dni, '900000000', 'guitarra acústica VOZZEX', 1, r.total, '', 'Shalom', 'Destino Editado', 'Seller', status, '']
  return [...commercial, r.id, 1, `${r.id}:1`, 1, 1, r.total, '', 'tradicional', account, '', rowFingerprint(commercial), '2026-12-17T19:12:06.641Z', 1]
}

describe.skipIf(!DB)('historical snapshot of the three corrected orders', () => {
  let fx: Fixture
  let sheet: FakeSheet
  beforeAll(() => {
    if (!/^postgresql:\/\/[^@]+@(127\.0\.0\.1|localhost):\d+\//.test(DB)) throw new Error('refusing to run: QA_SNAPSHOT_DB must be loopback')
    const root = resolve(__dirname, '../../../..')
    const script = readFileSync(resolve(root, 'supabase/release/order-sheet-snapshot-historical.sql'), 'utf8').replace(/^(BEGIN|COMMIT);$/gm, '')
    const sql = readFileSync(resolve(root, 'supabase/ci/order-sheet-snapshot-historical-fixture.sql'), 'utf8').replaceAll('-- {{HISTORICAL_SCRIPT}}', () => script)
    const out = execFileSync('psql', [DB, '-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1'], { input: sql, encoding: 'utf8' })
    fx = JSON.parse(out.split('\n').find((l) => l.startsWith('FIXTURE='))!.slice('FIXTURE='.length)) as Fixture
    sheet = new FakeSheet()
    sheet.data = SHEET.map((r) => sheetRow(fx.account, fx.order_confirmations.find((o) => o.id === r.id)!.order_status, r))
  }, 60_000)

  it('projects, for each order, exactly the row the sheet holds', () => {
    expect(fx.order_sheet_snapshots).toHaveLength(3)
    for (const [i, expected] of SHEET.entries()) {
      const live = fx.order_confirmations.find((o) => o.id === expected.id)!
      const sold = soldAs(live, fx.order_confirmation_items.filter((l) => l.order_id === expected.id), fx.order_sheet_snapshots.find((s) => s.order_id === expected.id))
      const projected = projectOrder(sold.order, sold.items, '')
      expect(projected.lines).toHaveLength(1)
      expect(compareRow(projected.lines[0].cells, sheet.data[i])).toEqual([])
    }
  })

  it('reconciles with zero differences', async () => {
    const report = await reconcileAccount(reader(fx as unknown as Record<string, Row[]>), sheet, fx.account)
    expect(report).toMatchObject({ differences: 0, eligibleOrders: 3, eligibleLines: 3, eligibleUnits: 3, eligibleCents: 60000, sheetLines: 3 })
    expect([report.missingKeys, report.extraKeys, report.contentMismatches, report.lineMismatches, report.orderAmountMismatches, report.projectionErrors]).toEqual([[], [], [], [], [], []])
  })

  it('control: without the snapshots the same sheet is reported as different', async () => {
    const report = await reconcileAccount(reader({ ...(fx as unknown as Record<string, Row[]>), order_sheet_snapshots: [] }), sheet, fx.account)
    expect(report.contentMismatches).toHaveLength(3)
    expect(report.missingKeys).toHaveLength(5)
  })

  it('leaves the outbox counters matching the sheet', () => {
    expect(fx.order_sheet_exports.map((x) => [x.exported_lines, x.exported_units, Number(x.exported_total)]).sort((a, b) => Number(a[2]) - Number(b[2]))).toEqual([[1, 1, 170], [1, 1, 180], [1, 1, 250]])
  })
})
