// @vitest-environment node
import { randomUUID } from 'node:crypto'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { createWorld, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { enablePayments, paymentsOps } from '@/lib/orders/payments/test-support/payments-ops'

let w: QaWorld
let p: ReturnType<typeof paymentsOps>
vi.setConfig({ testTimeout: 45_000, hookTimeout: 120_000 })
const snapshot = (order: string) => w.admin.rpc('fin02_close_snapshot', { p_account:w.acc,p_actor:w.logi.id,p_order:order })
const args = async (order: string) => {
  const r = await snapshot(order)
  expect(r.error).toBeNull()
  expect(r.data).toMatchObject({ok:true})
  return {p_account:w.acc,p_actor:w.logi.id,p_order:order,p_request:randomUUID(),
    p_expected_total:r.data.total,p_expected_paid:r.data.paid,p_expected_version:r.data.version,
    p_confirm_collected:true,p_declared_paid_at:new Date().toISOString()}
}
const close = (a: Awaited<ReturnType<typeof args>>) => w.admin.rpc('fin02_close_with_payment',a)
const closure = async (order: string) => {
  const r=await w.admin.from('order_admin_closures').select('order_id').eq('order_id',order).maybeSingle()
  expect(r.error).toBeNull()
  return r.data
}

describe.skipIf(!QA_ENABLED || process.env.FIN02_CANDIDATE_QA !== 'true')('FIN-02 candidate, disposable database only',()=>{
  beforeAll(async()=>{w=await createWorld();p=paymentsOps(w);await enablePayments(w,w.acc)})
  afterAll(async()=>{if(w) await w.dispose()})

  it('partial balance uses exact ledger, one closure and auditable payment; replay does not duplicate',async()=>{
    const {order}=await p.readyOrder('fin02-partial',100)
    await p.pay(order,'33.33')
    const a=await args(order)
    const results=await Promise.all([close(a),close(a)])
    for(const r of results){expect(r.error).toBeNull();expect(r.data).toMatchObject({ok:true,amount_registered:'66.67',balance:'0.00'})}
    expect(results.filter(r=>r.data.changed===true)).toHaveLength(1)
    expect(await p.financials(order)).toMatchObject({paid_confirmed:100,financial_status:'paid'})
    expect((await p.payments(order)).filter(x=>x.source==='formal_close')).toHaveLength(1)
    expect((await p.payments(order)).find(x=>x.source==='formal_close')).toMatchObject({amount:66.67,kind:'balance',status:'confirmed',registered_by:w.logi.id,confirmed_by:w.logi.id,method:null,operation_number:null,evidence_document_id:null})
    expect(await closure(order)).not.toBeNull()
    expect((await close({...a,p_confirm_collected:false})).data).toMatchObject({ok:false,reason:'request_key_conflict'})
    expect((await close({...a,p_request:randomUUID()})).data).toMatchObject({ok:false,reason:'already_closed'})
  })

  it('unpaid: explicit confirmation and declared date required; paid: no new payment',async()=>{
    const {order}=await p.readyOrder('fin02-unpaid',100)
    const a=await args(order)
    expect((await close({...a,p_confirm_collected:false})).data).toMatchObject({ok:false,reason:'collection_confirmation_required'})
    const missing=await w.admin.rpc('fin02_close_with_payment',{...a,p_declared_paid_at:null})
    expect(missing.data).toMatchObject({ok:false,reason:'declared_payment_date_required'})
    expect(await p.payments(order)).toHaveLength(0)
    expect(await closure(order)).toBeNull()
    const r=await close(a)
    expect(r.error).toBeNull()
    expect(r.data).toMatchObject({ok:true,amount_registered:'100.00'})
    expect((await p.payments(order))[0]).toMatchObject({kind:'full',status:'confirmed'})

    const b=await p.readyOrder('fin02-paid',100)
    await p.pay(b.order,'100.00')
    const z=await args(b.order)
    const done=await w.admin.rpc('fin02_close_with_payment',{...z,p_confirm_collected:false,p_declared_paid_at:null})
    expect(done.error).toBeNull()
    expect(done.data).toMatchObject({ok:true,amount_registered:'0.00',payment_id:null})
    expect(await p.payments(b.order)).toHaveLength(1)
  })

  it('stale snapshot or recorded payment prevents duplicate/uncertain settlement',async()=>{
    const {order}=await p.readyOrder('fin02-stale',100)
    const a=await args(order)
    await p.pay(order,'20.00')
    expect((await close(a)).data).toMatchObject({ok:false,reason:'stale'})
    expect(await closure(order)).toBeNull()
    const pending=await p.register(order,{p_amount:'10.00'})
    expect(pending.error).toBeNull()
    expect((await snapshot(order)).data).toMatchObject({ok:false,reason:'payment_under_review'})
    expect(await closure(order)).toBeNull()
  })

  it('voucher, permission and direct browser RPC gates',async()=>{
    const {order}=await p.order('fin02-no-voucher',100)
    expect((await snapshot(order)).data).toMatchObject({ok:false,reason:'voucher_not_validated'})
    const b=await p.readyOrder('fin02-auth',100)
    const a=await args(b.order)
    expect((await close({...a,p_actor:w.comm.id})).error?.code).toBe('42501')
    expect((await w.logi.client.rpc('fin02_close_with_payment',a)).error).not.toBeNull()
    expect((await w.logi.client.rpc('fin02_close_snapshot',{p_account:w.acc,p_actor:w.logi.id,p_order:b.order})).error).not.toBeNull()
    expect(await closure(b.order)).toBeNull()
  })

  it('failure AFTER payment confirmation rolls back ledger, financial state and closure',async()=>{
    const {order}=await p.readyOrder('fin02-rollback',123.47)
    const a=await args(order)
    const r=await close(a)
    expect(r.error?.message).toContain('fin02_qa_forced_failure')
    expect(await p.payments(order)).toHaveLength(0)
    expect(await p.financials(order)).toMatchObject({paid_confirmed:0,financial_status:'unpaid'})
    expect(await closure(order)).toBeNull()
  })
})
