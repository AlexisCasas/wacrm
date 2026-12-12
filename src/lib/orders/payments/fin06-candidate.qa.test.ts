// @vitest-environment node
import {randomUUID} from 'node:crypto'
import {afterAll,beforeAll,describe,expect,it,vi} from 'vitest'
import {createWorld,QA_ENABLED,type QaWorld} from '@/lib/orders/logistics/test-support/qa-env'
import {enablePayments,paymentsOps} from '@/lib/orders/payments/test-support/payments-ops'
import {setShipmentFlag} from '@/lib/orders/shalom/test-support/ready-order'
let w:QaWorld
let p:ReturnType<typeof paymentsOps>
let seq=0
vi.setConfig({testTimeout:45000,hookTimeout:120000})
const snapshot=(id:string)=>w.admin.rpc('fin02_close_snapshot',{p_account:w.acc,p_actor:w.logi.id,p_order:id})
const close=async(id:string)=>{
 const s=await snapshot(id);expect(s.error).toBeNull();expect(s.data).toMatchObject({ok:true})
 const args={p_account:w.acc,p_actor:w.logi.id,p_order:id,p_request:randomUUID(),p_expected_total:s.data.total,p_expected_paid:s.data.paid,p_expected_version:s.data.version,p_expected_generation:s.data.generation,p_confirm_collected:true,p_declared_paid_at:new Date().toISOString()}
 const r=await w.admin.rpc('fin02_close_with_payment',args);expect(r.error).toBeNull();expect(r.data).toMatchObject({ok:true})
 return {args,result:r.data}
}
const reopen=(id:string,generation=0,reason='Revisión logística',actor=w.sup.id,key=randomUUID())=>w.admin.rpc('fin06_reopen',{p_account:w.acc,p_actor:actor,p_order:id,p_request:key,p_expected_generation:generation,p_reason:reason})
const register=async(id:string)=>{const r=await w.admin.rpc('register_order_shipment',{p_account:w.acc,p_actor:w.logi.id,p_order:id,p_number:String(97654000+(++seq)),p_code:'FIN06',p_source:'manual'});expect(r.error).toBeNull();expect(r.data).toMatchObject({ok:true})}
const shipment=async(id:string)=>{const r=await w.admin.from('order_shipments').select('*').eq('order_id',id).maybeSingle();expect(r.error).toBeNull();return r.data}
const events=async(id:string)=>{const r=await w.admin.from('fin06_order_events').select('generation,event_type,actor_id,reason').eq('order_id',id).order('created_at');expect(r.error).toBeNull();return r.data}
describe.skipIf(!QA_ENABLED||process.env.FIN06_CANDIDATE_QA!=='true')('FIN-06 lifecycle integrated',()=>{
 beforeAll(async()=>{w=await createWorld();p=paymentsOps(w);await enablePayments(w,w.acc);await setShipmentFlag(w,w.acc,true)})
 afterAll(async()=>{if(w)await w.dispose()})
 it('supervisor reason, active tracking, immutable events, old request fencing, refinalize without payment duplication',async()=>{
  const {order,conv}=await p.readyOrder('fin06-cycle')
  const r=await w.admin.from('conversation_routing').upsert({conversation_id:conv,account_id:w.acc,stage:'logistics',version:1})
  expect(r.error).toBeNull()
  await register(order)
  const first=await close(order)
  expect(await shipment(order)).toMatchObject({tracking_state:'stopped',stop_reason:'formal_close'})
  expect((await reopen(order,0,'Motivo',w.logi.id)).error?.code).toBe('42501')
  expect((await reopen(order,0,' ')).data).toMatchObject({ok:false,reason:'reason_required'})
  const key=randomUUID(),reason='Verificar atención'
  const rr=await Promise.all([reopen(order,0,reason,w.sup.id,key),reopen(order,0,reason,w.sup.id,key)])
  for(const x of rr){expect(x.error).toBeNull();expect(x.data).toMatchObject({ok:true,generation:1,tracking:'active',routing:'returned_to_logistics'})}
  expect(rr.filter(x=>x.data.changed)).toHaveLength(1)
  expect(await shipment(order)).toMatchObject({tracking_state:'active',stop_reason:null,claim_token:null,lease_until:null})
  expect((await shipment(order))?.next_poll_at).not.toBeNull()
  expect((await snapshot(order)).data).toMatchObject({ok:true,balance:'0.00',generation:1})
  expect((await w.admin.rpc('fin02_close_with_payment',first.args)).data).toMatchObject({ok:false,reason:'stale'})
  expect((await w.admin.from('conversation_routing').select('stage').eq('conversation_id',conv).single()).data).toMatchObject({stage:'logistics'})
  const again=await close(order);expect(again.result).toMatchObject({amount_registered:'0.00'})
  expect(await p.payments(order)).toHaveLength(1)
  expect(await shipment(order)).toMatchObject({tracking_state:'stopped',stop_reason:'formal_close'})
  expect((await reopen(order,0,reason,w.sup.id,key)).data).toMatchObject({ok:false,reason:'stale'})
  expect(await events(order)).toEqual([expect.objectContaining({generation:0,event_type:'closed',actor_id:w.logi.id}),expect.objectContaining({generation:1,event_type:'reopened',actor_id:w.sup.id,reason}),expect.objectContaining({generation:1,event_type:'closed',actor_id:w.logi.id})])
  expect((await w.admin.from('order_admin_closures').select('order_id').eq('order_id',order)).data).toHaveLength(1)
  expect((await w.sup.client.rpc('fin06_reopen',{p_account:w.acc,p_actor:w.sup.id,p_order:order,p_request:randomUUID(),p_expected_generation:1,p_reason:'Direct'})).error).not.toBeNull()
 })
 it('no guide and manual stop stay untouched; legacy closure stays immutable',async()=>{
  const a=await p.readyOrder('fin06-no-guide');await close(a.order)
  expect((await reopen(a.order)).data).toMatchObject({ok:true,tracking:'unchanged'});expect(await shipment(a.order)).toBeNull()
  const b=await p.readyOrder('fin06-manual-stop');await register(b.order)
  expect((await w.admin.rpc('stop_order_shipment',{p_account:w.acc,p_actor:w.sup.id,p_order:b.order,p_reason:'manual'})).data).toMatchObject({ok:true})
  await close(b.order);expect((await reopen(b.order)).data).toMatchObject({ok:true,tracking:'unchanged'})
  expect(await shipment(b.order)).toMatchObject({tracking_state:'stopped',stop_reason:'manual',next_poll_at:null})
  const c=await p.readyOrder('fin06-legacy');expect((await w.admin.rpc('close_order_administratively',{p_account:w.acc,p_actor:w.logi.id,p_order:c.order})).data).toMatchObject({ok:true})
  expect((await reopen(c.order)).data).toMatchObject({ok:true,tracking:'unchanged'})
  expect((await snapshot(c.order)).data).toMatchObject({ok:true,generation:1})
  expect(await p.payments(c.order)).toHaveLength(0)
 })
 it('preserves newer human routing and previously required attention',async()=>{
  const {order,conv}=await p.readyOrder('fin06-attention')
  expect((await w.admin.from('conversation_routing').upsert({conversation_id:conv,account_id:w.acc,stage:'logistics',version:1})).error).toBeNull()
  await register(order)
  expect((await w.admin.from('order_shipments').update({tracking_state:'requires_attention',next_poll_at:null,claim_token:null,lease_until:null,last_error_kind:'order',last_error_code:'not_found'}).eq('order_id',order)).error).toBeNull()
  await close(order)
  const route=await w.admin.from('conversation_routing').select('version').eq('conversation_id',conv).single()
  expect((await w.admin.from('conversation_routing').update({version:route.data!.version+1,updated_by:w.sup.id}).eq('conversation_id',conv)).error).toBeNull()
  expect((await reopen(order)).data).toMatchObject({ok:true,routing:'review_routing',tracking:'requires_attention'})
  expect(await shipment(order)).toMatchObject({tracking_state:'requires_attention',next_poll_at:null,last_error_code:'not_found'})
  expect((await w.admin.from('conversation_routing').select('stage').eq('conversation_id',conv).single()).data).toMatchObject({stage:'commercial'})
 })
})
