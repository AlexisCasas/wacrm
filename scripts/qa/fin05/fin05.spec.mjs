import { test, expect, request as pwRequest } from '@playwright/test'
import { randomUUID } from 'node:crypto'
import { admin,seed,login,metaCalls,blockedCalls } from '../olva-fix01/common.mjs'
test.describe.configure({mode:'serial'})
const BASE='http://127.0.0.1:3100'
const endpoint=id=>`/api/orders/logistics/orders/${id}/admin-close-v2`
let logi,comm,out
let seq=0
const must=async p=>{const r=await p;if(r.error)throw new Error(r.error.code+': '+r.error.message);return r.data}
async function create(validate=true){
 const key=randomUUID(),phone=String(51900007000+(++seq)),name='FIN05 '+seq
 const c=await must(admin.from('contacts').insert({account_id:seed.account,user_id:seed.sup,phone,name}).select('id').single())
 const cv=await must(admin.from('conversations').insert({account_id:seed.account,user_id:seed.sup,contact_id:c.id}).select('id').single())
 await must(admin.from('conversation_routing').insert({conversation_id:cv.id,account_id:seed.account,stage:'logistics',version:1}))
 const o=await must(admin.from('order_confirmations').insert({account_id:seed.account,conversation_id:cv.id,contact_id:c.id,customer_name:name,phone,product:'QA',quantity:1,price:150,destination:'Lima',seller_name:'QA',confirmed_by_name:'QA',request_key:key,delivery_status:'held'}).select('id').single())
 const up=await logi.request.post('/api/orders/logistics/documents',{multipart:{request_key:randomUUID(),order_id:o.id,file:{name:'voucher.pdf',mimeType:'application/pdf',buffer:Buffer.from('%PDF-1.7\n% '+key)}}})
 expect(up.status(),await up.text()).toBeLessThan(300)
 if(validate){const v=await logi.request.post(`/api/orders/logistics/documents/${(await up.json()).document.id}/review`,{data:{action:'validate',reviewed_data:{dni:'12345678'}}});expect(v.status(),await v.text()).toBe(200)}
 return {id:o.id,conv:cv.id}
}
async function pay(id,amount){
 const now=new Date().toISOString()
 const r=await must(admin.rpc('register_order_payment',{p_account:seed.account,p_actor:seed.logi,p_order:id,p_request_key:randomUUID(),p_amount:amount,p_kind:amount==='150.00'?'full':'advance',p_method:'yape',p_operation_number:null,p_paid_at:now,p_evidence:null,p_notes:null,p_source:'manual',p_now:now}))
 expect(r.ok).toBe(true)
 const c=await must(admin.rpc('confirm_order_payment',{p_account:seed.account,p_actor:seed.logi,p_payment:r.payment_id,p_expected_version:r.row_version,p_overpayment_reason:null,p_now:now}))
 expect(c.ok).toBe(true)
}
const payments=id=>must(admin.from('order_payments').select('amount,status,source').eq('order_id',id))
const closure=id=>must(admin.from('order_admin_closures').select('order_id').eq('order_id',id))
async function modal(o){
 await logi.goto('/inbox?c='+o.conv)
 const b=logi.locator('section[aria-label="Finalizar pedido"]').getByRole('button',{name:'Finalizar pedido',exact:true})
 await expect(b).toBeEnabled({timeout:30000});await b.click()
 const d=logi.getByRole('dialog')
 await expect(d).toBeVisible()
 return d
}
const fill=async d=>{await d.getByRole('checkbox').check();await d.getByLabel('Fecha y hora del cobro').fill('2026-01-01T12:00')}
test.beforeAll(async({browser})=>{
 await must(admin.from('order_payment_settings').upsert({account_id:seed.account,order_payments_enabled:true,activated_at:'2020-01-01T00:00:00Z'}))
 for(const [k,email] of [['logi',seed.emails.logi],['comm',seed.emails.comm],['out',seed.emails.out]]){
  const p=await (await browser.newContext({baseURL:BASE})).newPage();await login(p,email)
  if(k==='logi')logi=p;else if(k==='comm')comm=p;else out=p
 }
})
test('partial balance: cancellation no writes, explicit confirmation and date, one payment, conditional routing',async()=>{
 const o=await create();await pay(o.id,'30.00')
 let d=await modal(o)
 await expect(d.getByText('S/ 120.00',{exact:true})).toBeVisible()
 await expect(d.getByRole('button',{name:'Confirmar finalización'})).toBeDisabled()
 await d.getByRole('button',{name:'Cancelar'}).click()
 expect(await closure(o.id)).toHaveLength(0)
 d=await modal(o);await fill(d)
 const reply = logi.waitForResponse(r=>r.request().method()==='POST'&&r.url().endsWith(endpoint(o.id)))
 await d.getByRole('button',{name:'Confirmar finalización'}).click()
 const res=await reply
 expect(res.status(),await res.text()).toBe(200)
 expect(await res.json()).toMatchObject({closed:true,balance:'0.00',amount_registered:'120.00'})
 await expect(d).not.toBeVisible({timeout:30000})
 expect(await payments(o.id)).toEqual(expect.arrayContaining([expect.objectContaining({amount:120,status:'confirmed',source:'formal_close'})]))
 expect(await payments(o.id)).toHaveLength(2)
 expect(await closure(o.id)).toHaveLength(1)
 expect((await must(admin.from('conversation_routing').select('stage').eq('conversation_id',o.conv).single())).stage).toBe('commercial')
})
test('already paid: no confirmation checkbox or date, no duplicate payment',async()=>{
 const o=await create();await pay(o.id,'150.00')
 const d=await modal(o)
 await expect(d.getByText('S/ 0.00',{exact:true})).toBeVisible()
 await expect(d.getByRole('checkbox')).toHaveCount(0)
 await d.getByRole('button',{name:'Confirmar finalización'}).click()
 await expect(d).not.toBeVisible({timeout:30000})
 expect(await payments(o.id)).toHaveLength(1)
 expect(await closure(o.id)).toHaveLength(1)
})
test('stale balance: require fresh confirmation, permissions and cross-origin rejection',async()=>{
 const o=await create();const d=await modal(o);await fill(d)
 await pay(o.id,'30.00')
 await d.getByRole('button',{name:'Confirmar finalización'}).click()
 await expect(d.getByRole('alert')).toContainText('El saldo cambió')
 await expect(d.getByText('S/ 120.00',{exact:true})).toBeVisible()
 await expect(d.getByRole('checkbox')).not.toBeChecked()
 await expect(d.getByRole('button',{name:'Confirmar finalización'})).toBeDisabled()
 expect(await closure(o.id)).toHaveLength(0)
 const anon=await pwRequest.newContext({baseURL:BASE})
 expect((await anon.get(endpoint(o.id))).status()).toBe(401);await anon.dispose()
 expect([403,404]).toContain((await comm.request.get(endpoint(o.id))).status())
 expect([403,404]).toContain((await out.request.get(endpoint(o.id))).status())
 for(const headers of [{origin:'https://foreign.invalid'},{origin:'http://localhost:3100'},{origin:BASE,'sec-fetch-site':'cross-site'},{}]){
  const refused=await logi.request.post(endpoint(o.id),{headers,data:{}})
  expect(refused.status(),await refused.text()).toBe(403)
  expect(await refused.json()).toMatchObject({error:'invalid_origin'})
 }
 expect(await closure(o.id)).toHaveLength(0)
 await d.getByRole('button',{name:'Cancelar'}).click()
})
test('voucher not validated is disabled; no external transport',async()=>{
 const o=await create(false);await logi.goto('/inbox?c='+o.conv)
 await expect(logi.locator('section[aria-label="Finalizar pedido"]').getByRole('button',{name:'Finalizar pedido',exact:true})).toBeDisabled({timeout:30000})
 expect(await closure(o.id)).toHaveLength(0)
 expect(metaCalls()).toHaveLength(0);expect(blockedCalls()).toHaveLength(0)
})

test('FIN-06 supervisor reopens from the logistics tab with a reason; paid order closes again without duplication',async({browser})=>{
 test.skip(process.env.FIN06_CANDIDATE_QA!=='true','FIN-06 candidate only')
 const o=await create();await pay(o.id,'150.00')
 const d=await modal(o);await d.getByRole('button',{name:'Confirmar finalización'}).click();await expect(d).not.toBeVisible({timeout:30000})
 const blocked=await logi.request.patch(endpoint(o.id),{headers:{origin:BASE},data:{request_key:randomUUID(),generation:0,reason:'QA'}})
 expect([403,404]).toContain(blocked.status())
 const sup=await (await browser.newContext({baseURL:BASE})).newPage();await login(sup,seed.emails.sup)
 await sup.goto('/inbox?c='+o.conv)
 await sup.getByRole('tab',{name:'Logística'}).click()
 const sec=sup.locator('section[aria-label="Finalizar pedido"]')
 await expect(sec.getByRole('button',{name:'Reabrir pedido'})).toBeVisible({timeout:30000})
 await sec.getByRole('button',{name:'Reabrir pedido'}).click()
 const dialog=sup.getByRole('dialog')
 await expect(dialog.getByRole('button',{name:'Confirmar reapertura'})).toBeDisabled()
 await dialog.getByLabel('Motivo de reapertura').fill('Revisión de atención QA')
 const reply=sup.waitForResponse(r=>r.request().method()==='PATCH'&&r.url().endsWith(endpoint(o.id)))
 await dialog.getByRole('button',{name:'Confirmar reapertura'}).click()
 const res=await reply;expect(res.status(),await res.text()).toBe(200)
 expect(await res.json()).toMatchObject({reopened:true,generation:1})
 await expect(dialog).not.toBeVisible({timeout:30000})
 expect(await payments(o.id)).toHaveLength(1)
 const next=await modal(o)
 await expect(next.getByText('S/ 0.00',{exact:true})).toBeVisible()
 await next.getByRole('button',{name:'Confirmar finalización'}).click()
 await expect(next).not.toBeVisible({timeout:30000})
 expect(await payments(o.id)).toHaveLength(1)
 expect(await closure(o.id)).toHaveLength(1)
})
