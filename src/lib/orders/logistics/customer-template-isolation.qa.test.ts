// @vitest-environment node
// Synthetic-only integration test against the disposable local Supabase stack.
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { createWorld, QA_ENABLED, type QaWorld } from './test-support/qa-env'
import { acquireQaLock, releaseQaLock } from '../shalom/test-support/qa-lock'
import { shalomOps } from '../shalom/test-support/shalom-ops'

let w: QaWorld
vi.setConfig({ testTimeout: 60000, hookTimeout: 570000 })
describe.skipIf(!QA_ENABLED)('customer-template isolated role and account boundaries', () => {
  beforeAll(async () => {
    await acquireQaLock()
    w = await createWorld()
    for (const account_id of [w.acc, w.accForeign]) {
      const { error } = await w.admin.from('order_logistics_settings').upsert({ account_id, summary_template_name: 'qa_summary', summary_template_language: 'es' })
      if (error) throw error
    }
  })
  afterAll(async () => { if (w) await w.dispose(); releaseQaLock() })

  it('executes all four RPCs as service role and prevents access across accounts and roles', async () => {
    const ops = shalomOps(w)
    const order = await ops.ready('customer-template', w.acc)
    const foreign = await ops.ready('customer-template-foreign', w.accForeign)
    const begin = (account: string, actor: string, orderId: string) => w.admin.rpc('begin_order_customer_template', { p_account: account, p_actor: actor, p_order: orderId, p_kind: 'summary' })
    const bad = await begin(w.acc, w.comm.id, order)
    expect(bad.error?.code).toBe('42501')
    const crossed = await begin(w.acc, w.logi.id, foreign)
    expect(crossed.error?.code).toBe('42501')
    const res = await begin(w.acc, w.logi.id, order)
    expect(res.error).toBeNull()
    expect(res.data).toMatchObject({ ok: true, attempt: 1 })
    const id = res.data.dispatch_id as string
    const foreignBegin = await begin(w.accForeign, w.foreign.id, foreign)
    expect(foreignBegin.error).toBeNull()
    expect(foreignBegin.data).toMatchObject({ ok: true })
    const visible = async (actor: typeof w.logi, row: string) => {
      const r = await actor.client.from('order_customer_template_dispatches').select('id').eq('id', row)
      expect(r.error).toBeNull()
      return r.data
    }
    expect(await visible(w.logi, id)).toHaveLength(1)
    expect(await visible(w.sup, id)).toHaveLength(1)
    expect(await visible(w.comm, id)).toHaveLength(0)
    expect(await visible(w.foreign, id)).toHaveLength(0)
    expect(await visible(w.logi, foreignBegin.data.dispatch_id)).toHaveLength(0)
    const anon = await w.anon.rpc('begin_order_customer_template', { p_account: w.acc, p_actor: w.logi.id, p_order: order, p_kind: 'summary' })
    expect(anon.error).not.toBeNull()
    const mark = await w.admin.rpc('mark_order_customer_template_sending', { p_account: w.acc, p_actor: w.logi.id, p_dispatch: id })
    expect(mark.error).toBeNull(); expect(mark.data).toMatchObject({ ok: true })
    const finish = await w.admin.rpc('finish_order_customer_template', { p_account: w.acc, p_actor: w.logi.id, p_dispatch: id, p_outcome: 'uncertain' })
    expect(finish.error).toBeNull(); expect(finish.data).toMatchObject({ ok: true, status: 'uncertain' })
    const resolve = await w.admin.rpc('resolve_order_customer_template', { p_account: w.acc, p_actor: w.sup.id, p_dispatch: id, p_resolution: 'confirmed_sent' })
    expect(resolve.error).toBeNull(); expect(resolve.data).toMatchObject({ ok: true, status: 'sent' })
  })
})
