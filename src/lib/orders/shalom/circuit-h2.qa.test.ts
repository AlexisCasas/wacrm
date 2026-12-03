// @vitest-environment node
// Local stack only; dedicated H2 workflow creates the migration before running this suite.
import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { createWorld, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { acquireQaLock, releaseQaLock } from './test-support/qa-lock'
import { clearCredentialsBreaker, mkReadyOrder, setShipmentFlag } from './test-support/ready-order'
import { registerShipment } from './service'
import { readShalomConfig } from './config'
import { pollOrderNow, runShalomTick } from './poller'
import { fakeResponse } from './providers'
import type { ShalomTrackingProvider } from './types'

let w: QaWorld
let clockMs = Date.now()+60000
const now=()=>new Date(clockMs)
const cfg=readShalomConfig({SHALOM_CONFIG_JSON:JSON.stringify({batchSize:10,timeoutMs:1000,intervalMinutes:{at_origin:1,in_transit:1,at_destination:60}})})
const shipments: string[]=[]
const state=async()=>{
  const r=await w.admin.from('shalom_provider_circuit').select('*').eq('id',1).single()
  if(r.error) throw r.error
  return r.data
}
viPlaceholder()
function viPlaceholder() { /* no timer mocking: DB leases use real wall clock */ }
describe.skipIf(!QA_ENABLED || process.env.SHALOM_H2_QA!=='true')('H2 persistent circuit with fake provider and real disposable database',()=>{
  beforeAll(async()=>{
    await acquireQaLock(); w=await createWorld(); await setShipmentFlag(w,w.acc,true)
    for(let i=0;i<12;i++){
      const order=await mkReadyOrder(w,w.acc,'h2-'+i)
      const r=await registerShipment(w.ctxOf(w.logi,w.acc),w.admin,order,{numero:String(85000000+i),codigo:'H201'},now())
      expect(r).toMatchObject({ok:true}); shipments.push(order)
    }
  },570000)
  afterAll(async()=>{
    if(w){await clearCredentialsBreaker(w);await w.dispose()}
    releaseQaLock()
  },90000)
  it('persists 503 rate limit, blocks manual and cron, then recovers through one probe and staged batches',async()=>{
    let calls=0
    let saturated=true
    const provider: ShalomTrackingProvider={name:'fake',async fetchTracking(query){
      calls++
      return saturated ? {httpStatus:503,body:{error:{code:'shalom_rate_limited',request_id:'01M8VZRJR51HT8W2PET74FY106'}},retryAfterSeconds:1800} : fakeResponse('origin',query.numero)
    }}
    const deps={provider,cfg,now,circuitEnabled:true}
    const first=await runShalomTick(w.admin,deps)
    expect(first).toMatchObject({paused:'rate_limited',circuitMode:'open',errors:0})
    expect(calls).toBe(1)
    expect(await state()).toMatchObject({mode:'open',next_probe_ms:clockMs+1800000,last_http_status:503,last_provider_code:'shalom_rate_limited',last_request_id:'01M8VZRJR51HT8W2PET74FY106',owner_token:null})
    expect((await runShalomTick(w.admin,deps)).circuitDenial).toBe('circuit_paused')
    expect(await pollOrderNow(w.admin,shipments[1],deps)).toBeNull()
    expect(calls).toBe(1)
    clockMs+=1800000; saturated=false
    for(const [budget,mode,stage] of [[1,'recovery',0],[3,'recovery',1],[5,'recovery',2],[10,'normal',0]] as const){
      const before=calls
      const r=await runShalomTick(w.admin,deps)
      expect(r.errors).toBe(0)
      expect(calls-before).toBe(budget)
      expect(await state()).toMatchObject({mode,recovery_stage:stage,owner_token:null})
      clockMs+=120000
    }
  },60000)
})
