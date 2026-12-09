import { afterEach, describe, expect, it, vi } from 'vitest'
import { initialCircuit } from './circuit-policy'
import { readShalomConfig } from './config'
import { pollOrderNow, runShalomTick } from './poller'
import type { ShalomTrackingProvider } from './types'

const NOW = new Date('2026-12-03T15:00:00Z')
const TOKEN='00000000-0000-4000-8000-000000000001'
const cfg=readShalomConfig({SHALOM_CONFIG_JSON:JSON.stringify({batchSize:2,timeoutMs:1000})})
const claims=[1,2].map(n=>({order_id:'order-'+n,account_id:'account',tracking_number:'8500000'+n,tracking_code:'H201',identifier_version:1,claim_token:'claim-'+n,first_failure_at:null,consecutive_failures:0,logistic_status:null}))
const response=(name: string, args: Record<string, unknown>)=>{
  if(name==='acquire_shalom_provider_circuit') return {data:{ok:true,token:TOKEN,budget:args.p_limit,state:initialCircuit()},error:null}
  if(name==='claim_shipment_polls') return {data:claims.slice(0,Number(args.p_limit)),error:null}
  if(name==='reserve_shalom_provider_attempt'||name==='save_shalom_provider_circuit') return {data:true,error:null}
  if(name==='apply_shipment_poll') return {data:{applied:true},error:null}
  return {data:{},error:null}
}
const makeProvider=()=>{
  const fetchTracking=vi.fn(async()=>({httpStatus:503,body:{error:{code:'shalom_rate_limited',request_id:'01M8VZRJR51HT8W2PET74FY106'}},retryAfterSeconds:1800}))
  const provider: ShalomTrackingProvider={name:'fake',fetchTracking}
  return {provider,fetchTracking}
}
const deps=(provider: ShalomTrackingProvider)=>({provider,cfg,now:()=>NOW,circuitEnabled:true})
afterEach(()=>vi.unstubAllEnvs())
describe('SHALOM-FIX-A order errors and provider headers',()=>{
  const old='2026-11-30T15:00:00Z'
  const run=async(answer: Awaited<ReturnType<ShalomTrackingProvider['fetchTracking']>>)=>{
    vi.stubEnv('SHALOM_CUSTOMER_MESSAGES_ENABLED','false')
    const info=vi.spyOn(console,'info').mockImplementation(()=>{})
    const rpc=vi.fn(async(name:string,args:Record<string,unknown>)=>name==='claim_shipment_polls'?{data:[{...claims[0],first_failure_at:old,consecutive_failures:3}],error:null}:response(name,args))
    await runShalomTick({rpc} as never,deps({name:'fake',fetchTracking:async()=>answer}))
    const applied=rpc.mock.calls.find(c=>c[0]==='apply_shipment_poll')?.[1]
    const logged=info.mock.calls.filter(c=>c[0]==='[shalom] provider outcome').map(c=>JSON.parse(String(c[1])))
    info.mockRestore()
    return {applied,logged}
  }
  const ok={status:{transito:{completo:true}},order:{}}
  it('an old failure plus "order not available" never asks for attention',async()=>{
    const {applied}=await run({httpStatus:200,body:{degraded_reason:'orden_no_disponible'}})
    expect(applied).toMatchObject({p_outcome:'degraded_order',p_attention:false})
    expect(applied?.p_next_poll_at).toBeTruthy()
  })
  it('a guide not found still asks for attention after the window',async()=>{
    expect((await run({httpStatus:404,body:null})).applied).toMatchObject({p_outcome:'not_found',p_attention:true})
  })
  it('logs Retry-After and the numeric quota of a limited answer',async()=>{
    const {logged}=await run({httpStatus:429,body:null,retryAfterSeconds:120,rateLimit:{limit:60,remaining:0,reset:1796415372}})
    expect(logged).toEqual([expect.objectContaining({outcome:'rate_limited',retryAfterSeconds:120,rateLimit:{limit:60,remaining:0,reset:1796415372}})])
  })
  it('a good answer is logged only when it is low on quota',async()=>{
    expect((await run({httpStatus:200,body:ok,rateLimit:{limit:60,remaining:16,reset:null}})).logged).toEqual([])
    expect((await run({httpStatus:200,body:ok})).logged).toEqual([])
    expect((await run({httpStatus:200,body:ok,rateLimit:{limit:60,remaining:15,reset:null}})).logged).toHaveLength(1)
  })
})
describe('H2 protected poller fail-closed boundaries',()=>{
  it('persists provider cooldown before shipment write, then releases unused claims',async()=>{
    vi.stubEnv('SHALOM_CUSTOMER_MESSAGES_ENABLED','false')
    const {provider,fetchTracking}=makeProvider()
    const rpc=vi.fn(async(name:string,args:Record<string,unknown>)=>response(name,args))
    const r=await runShalomTick({rpc} as never,deps(provider))
    expect(r).toMatchObject({applied:1,paused:'rate_limited',circuitMode:'open',errors:0})
    expect(fetchTracking).toHaveBeenCalledTimes(1)
    const names=rpc.mock.calls.map(c=>c[0])
    expect(names.indexOf('save_shalom_provider_circuit')).toBeLessThan(names.indexOf('apply_shipment_poll'))
    expect(rpc).toHaveBeenCalledWith('release_shipment_claims',{p_tokens:['claim-2'],p_next_poll_at:null})
    expect(rpc).toHaveBeenCalledWith('save_shalom_provider_circuit',expect.objectContaining({p_state:expect.objectContaining({nextProbeAt:NOW.getTime()+1800000}),p_release:true}))
  })
  it('stops on a failed shipment write without releasing the uncertain provider lease',async()=>{
    vi.stubEnv('SHALOM_CUSTOMER_MESSAGES_ENABLED','false')
    const {provider,fetchTracking}=makeProvider()
    const rpc=vi.fn(async(name:string,args:Record<string,unknown>)=>name==='apply_shipment_poll'?{data:null,error:{code:'XX000'}}:response(name,args))
    const r=await runShalomTick({rpc} as never,deps(provider))
    expect(r.circuitDenial).toBe('infrastructure')
    expect(fetchTracking).toHaveBeenCalledTimes(1)
    expect(rpc).toHaveBeenCalledWith('release_shipment_claims',{p_tokens:['claim-1','claim-2'],p_next_poll_at:null})
    expect(rpc.mock.calls.filter(([n,a])=>n==='save_shalom_provider_circuit'&&a.p_release===true)).toHaveLength(0)
    expect(rpc).toHaveBeenCalledWith('save_shalom_provider_circuit',expect.objectContaining({p_state:expect.objectContaining({nextProbeAt:NOW.getTime()+1800000}),p_release:false}))
  })
  it('a failed circuit write prevents applying the answer and querying the next guide',async()=>{
    vi.stubEnv('SHALOM_CUSTOMER_MESSAGES_ENABLED','false')
    const {provider,fetchTracking}=makeProvider()
    const rpc=vi.fn(async(name:string,args:Record<string,unknown>)=>name==='save_shalom_provider_circuit'?{data:null,error:{code:'XX000'}}:response(name,args))
    const r=await runShalomTick({rpc} as never,deps(provider))
    expect(r.circuitDenial).toBe('infrastructure')
    expect(fetchTracking).toHaveBeenCalledTimes(1)
    expect(rpc.mock.calls.some(([n])=>n==='apply_shipment_poll')).toBe(false)
    expect(rpc).toHaveBeenCalledWith('release_shipment_claims',{p_tokens:['claim-1','claim-2'],p_next_poll_at:null})
  })
  it('denied admission blocks cron and manual, including malformed database responses',async()=>{
    vi.stubEnv('SHALOM_CUSTOMER_MESSAGES_ENABLED','false')
    const {provider,fetchTracking}=makeProvider()
    const rpc=vi.fn(async(name:string,args:Record<string,unknown>)=>name==='acquire_shalom_provider_circuit'?{data:{ok:false,reason:'circuit_paused'},error:null}:response(name,args))
    expect((await runShalomTick({rpc} as never,deps(provider))).circuitDenial).toBe('circuit_paused')
    expect(await pollOrderNow({rpc} as never,'order-1',deps(provider))).toBeNull()
    expect(fetchTracking).not.toHaveBeenCalled()
    expect(rpc.mock.calls.some(([n])=>n==='claim_shipment_polls')).toBe(false)
  })
  it('a lost reservation or incompatible time budget never calls the provider',async()=>{
    vi.stubEnv('SHALOM_CUSTOMER_MESSAGES_ENABLED','false')
    const {provider,fetchTracking}=makeProvider()
    const rpc=vi.fn(async(name:string,args:Record<string,unknown>)=>name==='reserve_shalom_provider_attempt'?{data:false,error:null}:response(name,args))
    expect((await runShalomTick({rpc} as never,deps(provider))).circuitDenial).toBe('infrastructure')
    expect((await runShalomTick({rpc} as never,{...deps(provider),cfg:{...cfg,timeoutMs:120000}})).circuitDenial).toBe('time_budget')
    expect(fetchTracking).not.toHaveBeenCalled()
  })
})
describe('effective batch of ten inside the same time window',()=>{
  const ten=Array.from({length:10},(_,i)=>({...claims[0],order_id:'order-'+i,claim_token:'claim-'+i}))
  const run=async(msPerQuery: number)=>{
    vi.stubEnv('SHALOM_CUSTOMER_MESSAGES_ENABLED','false')
    let clockMs=NOW.getTime()
    const wall=vi.spyOn(Date,'now').mockImplementation(()=>clockMs)
    const fetchTracking=vi.fn(async()=>{clockMs+=msPerQuery;return {httpStatus:200,body:{status:{transito:{completo:true}},order:{}}}})
    const rpc=vi.fn(async(name:string,args:Record<string,unknown>)=>name==='claim_shipment_polls'?{data:ten.slice(0,Number(args.p_limit)),error:null}:response(name,args))
    const r=await runShalomTick({rpc} as never,{...deps({name:'fake',fetchTracking}),cfg:readShalomConfig({SHALOM_CONFIG_JSON:JSON.stringify({batchSize:10,timeoutMs:15000,leaseSeconds:600})})})
    wall.mockRestore()
    return {r,rpc,fetchTracking}
  }
  it('queries all ten at normal latency',async()=>{
    const {r,rpc,fetchTracking}=await run(2500)
    expect(r).toMatchObject({claimed:10,applied:10,errors:0})
    expect(r.circuitDenial).toBeUndefined()
    expect(fetchTracking).toHaveBeenCalledTimes(10)
    expect(rpc.mock.calls.some(([n])=>n==='release_shipment_claims')).toBe(false)
  })
  it('a slow provider stops at the deadline and releases what it did not reach',async()=>{
    const {r,rpc,fetchTracking}=await run(16000)
    expect(r).toMatchObject({claimed:10,applied:6,circuitDenial:'time_budget',errors:0})
    expect(fetchTracking).toHaveBeenCalledTimes(6)
    expect(rpc).toHaveBeenCalledWith('release_shipment_claims',{p_tokens:['claim-6','claim-7','claim-8','claim-9'],p_next_poll_at:null})
  })
})
