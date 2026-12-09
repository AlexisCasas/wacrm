import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'

import { sha256Hex } from '@/lib/orders/logistics/files'
import { activateReplacementCandidate } from './voucher-replacement-activation'

const accountId='11111111-1111-4111-8111-111111111111'
const userId='22222222-2222-4222-8222-222222222222'
const orderId='33333333-3333-4333-8333-333333333333'
const candidateId='44444444-4444-4444-8444-444444444444'
const bytes=new TextEncoder().encode('%PDF-1.7\ncorrected synthetic voucher')
const ctx={accountId,userId}
const input=()=>({orderId,candidateId,candidateVersion:2,logisticsVersion:4,shipmentVersion:1})
const success={ok:true,changed:true,activated:true,document_id:candidateId,
  logistics_version:5,identifier_version:2,guide_changed:true,destination_changed:false,notice_pending:true}

function fake(options:{tamper?:boolean;missing?:boolean;result?:Record<string,unknown>}={}) {
  const maybeSingle=vi.fn().mockResolvedValue({data:{
    id:candidateId,status:'pending_review',storage_bucket:'order-docs',storage_path:'fake/private',
    size_bytes:bytes.length,content_hash:options.tamper?'0'.repeat(64):sha256Hex(bytes),mime_type:'application/pdf',
  },error:null})
  const query:{select:ReturnType<typeof vi.fn>;eq:ReturnType<typeof vi.fn>;maybeSingle:ReturnType<typeof vi.fn>}={
    select:vi.fn(),eq:vi.fn(),maybeSingle,
  }
  query.select.mockReturnValue(query)
  query.eq.mockReturnValue(query)
  const download=vi.fn().mockResolvedValue({data:options.missing?null:new Blob([bytes]),
    error:options.missing?{message:'not found'}:null})
  const rpc=vi.fn().mockResolvedValue({data:options.result??success,error:null})
  const from=vi.fn().mockReturnValue(query)
  const db={from,storage:{from:vi.fn().mockReturnValue({download})},rpc} as unknown as SupabaseClient
  return {db,query,from,download,rpc}
}

describe('SHALOM-VR-04 isolated activation service',()=>{
  it('checks PRIVATE candidate bytes before asking SQL to switch',async()=>{
    const f=fake()
    const res=await activateReplacementCandidate(ctx,f.db,input())
    expect(res.ok).toBe(true)
    if(res.ok)expect(res.body).toMatchObject({activated:true,document_id:candidateId,notice_pending:true})
    expect(f.query.eq).toHaveBeenCalledWith('account_id',accountId)
    expect(f.query.eq).toHaveBeenCalledWith('order_id',orderId)
    expect(f.rpc).toHaveBeenCalledWith('activate_shalom_voucher_replacement',expect.objectContaining({
      p_account:accountId,p_actor:userId,p_order:orderId,
      p_candidate:candidateId,p_expected_shipment_version:1,
    }))
  })
  it('refuses replaced or missing storage before any write',async()=>{
    for(const setup of [{tamper:true},{missing:true}]){
      const f=fake(setup)
      const res=await activateReplacementCandidate(ctx,f.db,input())
      expect(res.ok).toBe(false)
      expect(f.rpc).not.toHaveBeenCalled()
    }
  })
  it('requires explicit concurrency versions',async()=>{
    const f=fake()
    const res=await activateReplacementCandidate(ctx,f.db,{...input(),logisticsVersion:null})
    expect(res.ok).toBe(false)
    expect(f.from).not.toHaveBeenCalled()
  })
  it('surfaces changed destination without guessing a new address',async()=>{
    const f=fake({result:{ok:false,reason:'destination_change_requires_separate_approval'}})
    const res=await activateReplacementCandidate(ctx,f.db,input())
    expect(res.ok).toBe(false)
    if(!res.ok)expect(res.error).toBe('destination_change_requires_separate_approval')
  })
  it('forwards SQL destination_changed to the UI only when activated successfully',async()=>{
    const f=fake({result:{...success,destination_changed:true}})
    const res=await activateReplacementCandidate(ctx,f.db,input())
    expect(res.ok).toBe(true)
    if(res.ok)expect(res.body).toMatchObject({activated:true,changed:true,destination_changed:true,recipient_changed:false,notice_pending:true})
    expect(f.rpc).toHaveBeenCalledTimes(1)
  })
  it('does not report a destination correction for normal same-destination activations',async()=>{
    const f=fake()
    const res=await activateReplacementCandidate(ctx,f.db,input())
    expect(res.ok).toBe(true)
    if(res.ok)expect(res.body.destination_changed).toBe(false)
  })

  it('replayed activation does not send or recreate the voucher',async()=>{
    const f=fake({result:{...success,changed:false,guide_changed:false}})
    const res=await activateReplacementCandidate(ctx,f.db,input())
    expect(res.ok).toBe(true)
    if(res.ok)expect(res.body.changed).toBe(false)
    expect(f.rpc).toHaveBeenCalledTimes(1)
  })
})
