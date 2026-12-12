// @vitest-environment node
import { randomUUID } from 'node:crypto'
import { afterAll,beforeAll,describe,expect,it,vi } from 'vitest'
import { createWorld,QA_ENABLED,type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { enablePayments,paymentsOps } from '@/lib/orders/payments/test-support/payments-ops'
import { setShipmentFlag } from '@/lib/orders/shalom/test-support/ready-order'

let w: QaWorld
let p: ReturnType<typeof paymentsOps>
let n=0
vi.setConfig({testTimeout:45000,hookTimeout:120000})
const register=async(order:string)=>{
  const r=await w.admin.rpc('register_order_shipment',{p_account:w.acc,p_actor:w.logi.id,p_order:order,p_number:String(87654000+(++n)),p_code:'FIN03',p_source:'manual'})
  expect(r.error).toBeNull()
  return r.data
}
const shipment=async(order:string)=>{
  const r=await w.admin.from('order_shipments').select('*').eq('order_id',order).maybeSingle()
  expect(r.error).toBeNull()
  return r.data
}
const finalize=async(order:string)=>{
  const s=await w.admin.rpc('fin02_close_snapshot',{p_account:w.acc,p_actor:w.logi.id,p_order:order})
  expect(s.error).toBeNull()
  expect(s.data).toMatchObject({ok:true})
  const r=await w.admin.rpc('fin02_close_with_payment',{p_account:w.acc,p_actor:w.logi.id,p_order:order,p_request:randomUUID(),
    p_expected_total:s.data.total,p_expected_paid:s.data.paid,p_expected_version:s.data.version,p_confirm_collected:true,p_declared_paid_at:new Date().toISOString()})
  expect(r.error).toBeNull()
  expect(r.data).toMatchObject({ok:true})
}
const claim=(order:string)=>w.admin.rpc('claim_shipment_polls',{p_limit:1,p_order:order,p_now:new Date(Date.now()+1000).toISOString()})

describe.skipIf(!QA_ENABLED||process.env.FIN03_CANDIDATE_QA!=='true')('FIN-03 integrated candidate',()=>{
 beforeAll(async()=>{w=await createWorld();p=paymentsOps(w);await enablePayments(w,w.acc);await setShipmentFlag(w,w.acc,true)})
 afterAll(async()=>{if(w)await w.dispose()})
 it('stops active shipment, invalidates held claim, suppresses pending arrival and ignores late result',async()=>{
   const {order,conv}=await p.readyOrder('fin03-active')
   expect(await register(order)).toMatchObject({ok:true})
   const upd=await w.admin.from('order_shipments').update({logistic_status:'at_destination',destination_episode:1,destination_entered_at:new Date().toISOString(),destination_entered_source:'observed'}).eq('order_id',order)
   expect(upd.error).toBeNull()
   const message=await w.admin.from('order_shipment_messages').insert({account_id:w.acc,order_id:order,destination_episode:1,kind:'destination_arrival_customer',status:'pending',conversation_id:conv,next_attempt_at:new Date().toISOString()}).select('id').single()
   expect(message.error).toBeNull()
   const claimed=await claim(order)
   expect(claimed.error).toBeNull()
   expect(claimed.data).toHaveLength(1)
   const held=claimed.data[0]
   const allowed=()=>w.admin.rpc('fin03_poll_permitted',{p_account:w.acc,p_order:order,p_token:held.claim_token,p_version:held.identifier_version})
   expect((await allowed()).data).toBe(true)
   await finalize(order)
   expect(await shipment(order)).toMatchObject({tracking_state:'stopped',stop_reason:'formal_close',logistic_status:'at_destination',next_poll_at:null,claim_token:null,lease_until:null})
   expect((await allowed()).data).toBe(false)
   expect((await claim(order)).data).toEqual([])
   expect((await w.admin.rpc('release_shipment_claims',{p_tokens:[held.claim_token],p_next_poll_at:new Date().toISOString()})).data).toBe(0)
   const now=new Date().toISOString()
   const late=await w.admin.rpc('apply_shipment_poll',{p_account:w.acc,p_order:order,p_claim_token:held.claim_token,p_identifier_version:held.identifier_version,p_started_at:now,p_finished_at:now,p_trigger:'cron',p_outcome:'ok',p_http_status:200,p_latency_ms:1,p_normalized:'delivered',p_raw_summary:{},p_raw_hash:null,p_destination_at:null,p_next_poll_at:now,p_attention:false,p_error_code:null,p_now:now})
   expect(late.error).toBeNull()
   expect(late.data).toMatchObject({applied:false,reason:'not_active'})
   expect(await shipment(order)).toMatchObject({tracking_state:'stopped',logistic_status:'at_destination',next_poll_at:null})
   const m=await w.admin.from('order_shipment_messages').select('status,error_code,next_attempt_at').eq('id',message.data!.id).single()
   expect(m.data).toMatchObject({status:'skipped',error_code:'formal_order_closed',next_attempt_at:null})
   expect((await w.admin.rpc('claim_shipment_messages',{p_limit:1,p_order:order})).data).toEqual([])
   const reactivation=await w.admin.from('order_shipments').update({tracking_state:'active',stop_reason:null,stopped_by:null,stopped_at:null,next_poll_at:now}).eq('order_id',order)
   expect(reactivation.error?.message).toContain('formal_order_closed')
 })
 it('without guide: does not create a shipment and refuses subsequent registration',async()=>{
   const {order}=await p.readyOrder('fin03-no-guide')
   await finalize(order)
   expect(await shipment(order)).toBeNull()
   const r=await w.admin.from('order_shipments').insert({account_id:w.acc,order_id:order,tracking_number:'987654321',tracking_code:'FIN03',identifier_source:'manual',created_by:w.logi.id,next_poll_at:new Date().toISOString()})
   expect(r.error?.message).toContain('formal_order_closed')
   expect(await shipment(order)).toBeNull()
 })
 it('open order is unaffected; manual stop reason is preserved on closing',async()=>{
   const a=await p.readyOrder('fin03-open')
   const b=await p.readyOrder('fin03-stopped')
   expect(await register(a.order)).toMatchObject({ok:true})
   expect(await register(b.order)).toMatchObject({ok:true})
   const s=await w.admin.rpc('stop_order_shipment',{p_account:w.acc,p_actor:w.sup.id,p_order:b.order,p_reason:'manual'})
   expect(s.error).toBeNull()
   expect(s.data).toMatchObject({ok:true})
   await finalize(b.order)
   expect(await shipment(b.order)).toMatchObject({tracking_state:'stopped',stop_reason:'manual'})
   expect((await claim(a.order)).data).toHaveLength(1)
 })
})
