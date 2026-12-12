// @vitest-environment node
import { randomUUID } from 'node:crypto'
import { afterAll,beforeAll,describe,expect,it,vi } from 'vitest'
import { createWorld,QA_ENABLED,type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { enablePayments,paymentsOps } from '@/lib/orders/payments/test-support/payments-ops'

let w: QaWorld
let p: ReturnType<typeof paymentsOps>
vi.setConfig({testTimeout:45000,hookTimeout:120000})
const incident=(order:string,type='AUD-06')=>w.admin.rpc('create_logistics_incident',{
 p_account:w.acc,p_actor:w.logi.id,p_request_key:randomUUID(),p_type:type,p_subject_kind:'order',p_subject_id:order})
const finalize=async(order:string)=>{
 const s=await w.admin.rpc('fin02_close_snapshot',{p_account:w.acc,p_actor:w.logi.id,p_order:order})
 expect(s.error).toBeNull()
 expect(s.data).toMatchObject({ok:true})
 const r=await w.admin.rpc('fin02_close_with_payment',{p_account:w.acc,p_actor:w.logi.id,p_order:order,p_request:randomUUID(),
 p_expected_total:s.data.total,p_expected_paid:s.data.paid,p_expected_version:s.data.version,p_confirm_collected:true,p_declared_paid_at:new Date().toISOString()})
 expect(r.error).toBeNull()
 expect(r.data).toMatchObject({ok:true})
}
const row=async(id:string)=>{
 const r=await w.admin.from('logistics_incidents').select('*').eq('id',id).single()
 expect(r.error).toBeNull()
 return r.data
}
describe.skipIf(!QA_ENABLED||process.env.FIN04_CANDIDATE_QA!=='true')('FIN-04 integrated audit exclusion candidate',()=>{
 beforeAll(async()=>{
   w=await createWorld();p=paymentsOps(w);await enablePayments(w,w.acc)
   const r=await w.admin.from('logistics_incident_settings').upsert({account_id:w.acc,enabled:true})
   expect(r.error).toBeNull()
 })
 afterAll(async()=>{if(w)await w.dispose()})
 it('resolves ordinary incidents with historical events; does not close financial/late cancellation exceptions or unrelated orders',async()=>{
   const a=await p.readyOrder('fin04-closed')
   const b=await p.readyOrder('fin04-open')
   const results=await Promise.all([incident(a.order),incident(a.order,'AUD-11'),incident(a.order,'AUD-12'),incident(b.order)])
   for(const r of results){expect(r.error).toBeNull();expect(r.data).toMatchObject({ok:true})}
   const [ordinary,financial,cancellation,other]=results.map(r=>r.data.incident_id as string)
   await finalize(a.order)
   expect(await row(ordinary)).toMatchObject({status:'resolved',resolution:'pedido_finalizado',row_version:3})
   const events=await w.admin.from('logistics_incident_events').select('event_type,reason,actor_role').eq('incident_id',ordinary).order('version')
   expect(events.error).toBeNull()
   expect(events.data).toEqual([expect.objectContaining({event_type:'created'}),expect.objectContaining({event_type:'assigned',reason:'pedido_finalizado',actor_role:'system'}),expect.objectContaining({event_type:'resolved',reason:'pedido_finalizado',actor_role:'system'})])
   for(const id of [financial,cancellation,other])expect(await row(id)).toMatchObject({status:'detected'})
   expect((await incident(a.order,'AUD-09')).error?.message).toContain('formal_order_closed')
   expect((await incident(b.order,'AUD-09')).data).toMatchObject({ok:true})
 })
 it('historical indicators exclude closed orders without shipment, but keep the identical open-order condition',async()=>{
   const a=await p.readyOrder('fin04-history-close')
   const b=await p.readyOrder('fin04-history-open')
   const now=new Date(Date.now()+4*86400000).toISOString()
   const findings=()=>w.admin.rpc('logistics_history_findings',{p_account:w.acc,p_now:now})
   const before=await findings()
   expect(before.error).toBeNull()
   expect(before.data).toEqual(expect.arrayContaining([expect.objectContaining({type_code:'NEW-01',order_id:a.order}),expect.objectContaining({type_code:'NEW-01',order_id:b.order})]))
   await finalize(a.order)
   const after=await findings()
   expect(after.error).toBeNull()
   expect(after.data).not.toEqual(expect.arrayContaining([expect.objectContaining({type_code:'NEW-01',order_id:a.order})]))
   expect(after.data).toEqual(expect.arrayContaining([expect.objectContaining({type_code:'NEW-01',order_id:b.order})]))
 })
 it('legacy administrative closure is excluded without writing a new payment or changing historical incidents',async()=>{
   const a=await p.readyOrder('fin04-legacy')
   const i=await incident(a.order)
   expect(i.error).toBeNull()
   const c=await w.admin.rpc('close_order_administratively',{p_account:w.acc,p_actor:w.logi.id,p_order:a.order})
   expect(c.error).toBeNull()
   expect(c.data).toMatchObject({ok:true})
   expect(await row(i.data.incident_id)).toMatchObject({status:'detected'})
   expect(await p.payments(a.order)).toHaveLength(0)
   const board=await w.logi.client.from('logistics_incident_board').select('id').eq('id',i.data.incident_id)
   expect(board.error).toBeNull()
   expect(board.data).toEqual([])
   expect((await incident(a.order,'AUD-09')).error?.message).toContain('formal_order_closed')
 })
})
