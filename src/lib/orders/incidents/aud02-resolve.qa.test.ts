// @vitest-environment node
/**
 * AUD-02 end to end against the REAL local Supabase: an ambiguous voucher opens the incident, a person associates it, the incident is resolved
 * with its history kept. Synthetic data only. Skipped unless LOCAL_URL is set (see logistics/test-support/qa-env).
 */
import { randomUUID } from 'node:crypto'

import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'

import { associateDocument, processBulkDocument } from '@/lib/orders/logistics/bulk'
import { uploadVoucher } from '@/lib/orders/logistics/documents'
import type { VoucherOcrProvider } from '@/lib/orders/logistics/ocr/types'
import { createWorld, pdfBytes, QA_ENABLED, type QaActor, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'

let w: QaWorld
let n = 0
// every voucher gets its own two orders: an order that already received a voucher stops being a candidate
let dni = ''
let phone = ''

const provider: VoucherOcrProvider = {
  name: 'fake',
  extract: async () => ({ provider: 'fake', fields: { dni: { value: dni, confidence: 0.95 }, phone: { value: phone, confidence: 0.95 } } }),
}

async function ambiguousVoucher() {
  const name = `aud02-${(n += 1)}`
  dni = `2000000${n}`
  phone = `5192000000${n}`
  const orderId = await w.mkOrder(w.acc, `${name}-a`, { dni, phone })
  await w.mkOrder(w.acc, `${name}-b`, { dni, phone })
  const r = await uploadVoucher(w.ctxOf(w.logi, w.acc), w.admin, { fileName: `${name}.pdf`, bytes: pdfBytes(name), orderId: null, batchId: randomUUID(), requestKey: `${w.tag}-${name}`, allowDuplicate: false })
  if (!r.ok) throw new Error(`upload: ${r.status} ${r.error}`)
  const id = r.body.document.id
  w.track(((await w.admin.from('order_documents').select('storage_path').eq('id', id).single()).data as { storage_path: string }).storage_path)
  const p = await processBulkDocument(w.ctxOf(w.logi, w.acc), w.admin, { provider }, id)
  if (!p.ok || p.body.outcome !== 'pending') throw new Error('expected an ambiguous voucher')
  return { doc: id, order: orderId }
}
const incident = async (documentId: string) =>
  (await w.admin.from('logistics_incidents').select('id, status, assignee_user_id, resolved_by, row_version').eq('type_code', 'AUD-02').eq('subject_id', documentId)).data as Array<{ id: string; status: string; assignee_user_id: string | null; resolved_by: string | null; row_version: number }>
const history = async (incidentId: string) =>
  ((await w.admin.from('logistics_incident_events').select('event_type, version').eq('incident_id', incidentId).order('version')).data as Array<{ event_type: string }>).map((e) => e.event_type)
const associate = (documentId: string, orderId: string, actor: QaActor) => associateDocument(w.ctxOf(actor, w.acc), w.admin, documentId, orderId)
const takeAs = async (actor: QaActor, id: string) => {
  const { data, error } = await w.admin.rpc('assign_logistics_incident', { p_account: w.acc, p_actor: actor.id, p_request_key: randomUUID(), p_incident: id, p_expected_version: 1, p_assignee: actor.id })
  if (error || (data as { ok?: boolean }).ok !== true) throw new Error('take')
}

vi.setConfig({ testTimeout: 30_000, hookTimeout: 120_000 })

describe.skipIf(!QA_ENABLED)('AUD-02 is resolved only by a manual association', () => {
  beforeAll(async () => {
    w = await createWorld()
    const on = await w.admin.from('logistics_incident_settings').upsert({ account_id: w.acc, enabled: true })
    if (on.error) throw on.error
  })
  afterAll(async () => {
    await w?.dispose()
  })

  it('resolves a free incident with the person who associated, keeps the history and is idempotent', async () => {
    const { doc, order } = await ambiguousVoucher()
    const [open] = await incident(doc)
    expect(open.status).toBe('detected')

    const first = await associate(doc, order, w.logi)
    expect(first.ok).toBe(true)
    const [done] = await incident(doc)
    expect(done).toMatchObject({ status: 'resolved', resolved_by: w.logi.id, assignee_user_id: w.logi.id })
    expect(await history(done.id)).toEqual(['created', 'assigned', 'resolved'])

    const again = await associate(doc, order, w.logi)
    expect(again.ok).toBe(true)
    expect(await incident(doc)).toEqual([done])
    expect(await history(done.id)).toEqual(['created', 'assigned', 'resolved'])
  })

  it('does not close an incident another logistics person holds; a supervisor association does', async () => {
    const { doc, order } = await ambiguousVoucher()
    const [open] = await incident(doc)
    await takeAs(w.logi2, open.id)

    expect((await associate(doc, order, w.logi)).ok).toBe(true)
    expect((await incident(doc))[0]).toMatchObject({ status: 'in_progress', assignee_user_id: w.logi2.id, resolved_by: null })

    expect((await associate(doc, order, w.sup)).ok).toBe(true)
    expect((await incident(doc))[0]).toMatchObject({ status: 'resolved', resolved_by: w.sup.id, assignee_user_id: w.logi2.id })
  })

  it('leaves the incident untouched when the association is refused', async () => {
    const { doc, order } = await ambiguousVoucher()
    const refused = await associate(doc, order, w.comm)
    expect(refused.ok).toBe(false)
    expect((await incident(doc))[0]).toMatchObject({ status: 'detected', assignee_user_id: null })
  })
})
