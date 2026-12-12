// @vitest-environment node
import {execFileSync} from 'node:child_process'
import {randomUUID} from 'node:crypto'
import {afterAll,beforeAll,describe,expect,it,vi} from 'vitest'
import {createWorld,QA_ENABLED,type QaWorld} from '@/lib/orders/logistics/test-support/qa-env'
import {enablePayments,paymentsOps} from '@/lib/orders/payments/test-support/payments-ops'
import {setShipmentFlag} from '@/lib/orders/shalom/test-support/ready-order'
let w:QaWorld
let p:ReturnType<typeof paymentsOps>
vi.setConfig({testTimeout:45000,hookTimeout:120000})
const audit=(verified:boolean,account=w.acc,cutoff='2099-01-01T00:00:00Z')=>{
 const db=process.env.FIN07_DB_URL??''
 if(!/^postgresql:\/\/[^\s]+@(?:127\.0\.0\.1|localhost):\d+\//.test(db))throw Error('FIN07 QA requires loopback')
 return JSON.parse(execFileSync('psql',[db,'-X','-qAt','-v','ON_ERROR_STOP=1','-v','account_id='+account,'-v','closed_before='+cutoff,'-v','pen_verified='+String(verified),'-f','scripts/qa/fin07/dry-run.sql'],{encoding:'utf8',timeout:125000}))
}
const close=async(order:string)=>{const r=await w.admin.rpc('close_order_administratively',{p_account:w.acc,p_actor:w.logi.id,p_order:order});expect(r.error).toBeNull();expect(r.data).toMatchObject({ok:true})}
type Item={order_id:string;fingerprint:string;blockers:string[];payment_action:string;balance:string}
const row=(a:{rows:Item[]},id:string)=>{const r=a.rows.find(x=>x.order_id===id);expect(r).toBeDefined();return r!}
describe.skipIf(!QA_ENABLED||process.env.FIN07_CANDIDATE_QA!=='true')('FIN-07 read-only historical manifest',()=>{
 beforeAll(async()=>{w=await createWorld();p=paymentsOps(w);await enablePayments(w,w.acc);await setShipmentFlag(w,w.acc,true)})
 afterAll(async()=>{if(w)await w.dispose()})
 it('exact balance, paid, no guide, active, pending and post-close contradiction; deterministic and no writes',async()=>{
  const a=await p.readyOrder('fin07-partial',150);await p.pay(a.order,'30.00')
  const reg=await w.admin.rpc('register_order_shipment',{p_account:w.acc,p_actor:w.logi.id,p_order:a.order,p_number:'987650001',p_code:'FIN07',p_source:'manual'});expect(reg.data).toMatchObject({ok:true})
  await close(a.order)
  const b=await p.readyOrder('fin07-paid',150);await p.pay(b.order,'150.00');await close(b.order)
  const c=await p.readyOrder('fin07-recorded',150);await close(c.order)
  const pending=await p.register(c.order);expect(pending.data).toMatchObject({ok:true})
  const d=await p.readyOrder('fin07-correction',150);const pay=await p.pay(d.order,'30.00');await close(d.order)
  const voided=await p.voidPayment(pay);expect(voided.data).toMatchObject({ok:true})
  const open=await p.readyOrder('fin07-open',150)
  const m=audit(true),again=audit(true)
  expect(m).toMatchObject({mode:'read_only',apply_allowed:false,account_exists:true,summary:{closures:4,eligible_balance_orders:1,eligible_balance_PEN:'120.00',no_new_payment:1,held:2,active_to_stop:1,no_shipment:3}})
  expect(row(m,a.order)).toMatchObject({balance:'120.00',payment_action:'reconcile_balance',tracking_action:'stop',date_of_collection:null,requires_unknown_date_support:true,blockers:[]})
  expect(row(m,b.order)).toMatchObject({payment_action:'no_new_payment',tracking_action:'no_shipment'})
  expect(row(m,c.order).blockers).toContain('payment_under_review')
  expect(row(m,d.order).blockers).toContain('post_close_financial_change')
  expect(m.rows.map((r:Item)=>r.order_id)).not.toContain(open.order)
  expect(again.rows).toEqual(m.rows)
  const unverified=audit(false)
  expect(row(unverified,a.order).blockers).toContain('pen_scope_unverified')
  expect(audit(true,w.acc,'2000-01-01T00:00:00Z').rows).toEqual([])
  expect(audit(true,randomUUID())).toMatchObject({account_exists:false,rows:[]})
  expect(await p.payments(a.order)).toHaveLength(1)
  expect(await p.financials(a.order)).toMatchObject({paid_confirmed:30})
  expect((await w.admin.from('order_shipments').select('tracking_state').eq('order_id',a.order).single()).data).toMatchObject({tracking_state:'active'})
  await p.pay(a.order,'20.00')
  const changed=row(audit(true),a.order)
  expect(changed.balance).toBe('100.00');expect(changed.fingerprint).not.toBe(row(m,a.order).fingerprint)
 })
 it('post-FIN06 excludes reopened and V2 orders, not just latest closed state',async()=>{
  if(!audit(true).lifecycle_schema)return
  const a=await p.readyOrder('fin07-reopened',150);await close(a.order)
  const rr=await w.admin.rpc('fin06_reopen',{p_account:w.acc,p_actor:w.sup.id,p_order:a.order,p_request:randomUUID(),p_expected_generation:0,p_reason:'QA review'})
  expect(rr.data).toMatchObject({ok:true})
  expect(row(audit(true),a.order).blockers).toContain('v2_lifecycle_excluded')
  const b=await p.readyOrder('fin07-v2',150);await p.pay(b.order,'150.00')
  const s=await w.admin.rpc('fin02_close_snapshot',{p_account:w.acc,p_actor:w.logi.id,p_order:b.order})
  const z=await w.admin.rpc('fin02_close_with_payment',{p_account:w.acc,p_actor:w.logi.id,p_order:b.order,p_request:randomUUID(),p_expected_total:s.data.total,p_expected_paid:s.data.paid,p_expected_version:s.data.version,p_expected_generation:s.data.generation,p_confirm_collected:false,p_declared_paid_at:null})
  expect(z.data).toMatchObject({ok:true})
  expect(row(audit(true),b.order).blockers).toContain('v2_lifecycle_excluded')
 })
})
