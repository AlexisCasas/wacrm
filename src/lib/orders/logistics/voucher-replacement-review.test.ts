import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'

import { reviewReplacementCandidate, withdrawReplacementCandidate } from './voucher-replacement-review'

const accountId = '11111111-1111-4111-8111-111111111111'
const userId = '22222222-2222-4222-8222-222222222222'
const orderId = '33333333-3333-4333-8333-333333333333'
const candidateId = '44444444-4444-4444-8444-444444444444'
const ctx = {accountId,userId}

const review = () => ({
  orderId,candidateId,number:'12345678',code:'ABC123',destination:'Huancayo',dni:'12345678',expectedVersion:1,
})
const fake = (data: unknown) => {
  const rpc = vi.fn().mockResolvedValue({data,error:null})
  return {admin: {rpc} as unknown as SupabaseClient,rpc}
}

describe('SHALOM-VR-03 no-activation review and withdrawal',() => {
  it('reviews a guide without activating V2',async()=>{
    const f=fake({ok:true,changed:true,row_version:2,destination_changed:true})
    const res=await reviewReplacementCandidate(ctx,f.admin,review())
    expect(res).toEqual({ok:true,status:200,body:{changed:true,row_version:2,activated:false,destination_changed:true,recipient_changed:false}})
    expect(f.rpc).toHaveBeenCalledWith('review_shalom_voucher_replacement',expect.objectContaining({
      p_actor:userId,p_account:accountId,p_order:orderId,p_candidate:candidateId,
      p_number:'12345678',p_code:'ABC123',
    }))
  })
  it('rejects invalid guide format before any RPC',async()=>{
    const f=fake({})
    const res=await reviewReplacementCandidate(ctx,f.admin,{...review(),number:'not-a-guide'})
    expect(res.ok).toBe(false)
    expect(f.rpc).not.toHaveBeenCalled()
  })
  it('limits the reviewed destination to the 150 characters of the order editor',async()=>{
    const ok=fake({ok:true,changed:true,row_version:2})
    expect((await reviewReplacementCandidate(ctx,ok.admin,{...review(),destination:'D'.repeat(150)})).ok).toBe(true)
    const no=fake({})
    expect((await reviewReplacementCandidate(ctx,no.admin,{...review(),destination:'D'.repeat(151)})).ok).toBe(false)
    expect(no.rpc).not.toHaveBeenCalled()
  })
  it('requires a well formed recipient DNI before any RPC',async()=>{
    for(const dni of [undefined,'','1234567','1234567A','1234567890123',12345678]){
      const f=fake({})
      const res=await reviewReplacementCandidate(ctx,f.admin,{...review(),dni})
      expect(res).toMatchObject({ok:false,error:'invalid_dni'})
      expect(f.rpc).not.toHaveBeenCalled()
    }
    const ok=fake({ok:true,changed:true,row_version:2,recipient_changed:true})
    expect(await reviewReplacementCandidate(ctx,ok.admin,{...review(),dni:'001234567'})).toMatchObject({ok:true,body:{recipient_changed:true}})
    expect(ok.rpc).toHaveBeenCalledWith('review_shalom_voucher_replacement',expect.objectContaining({p_dni:'001234567'}))
  })
  it('does not disguise a guide used by another order',async()=>{
    const f=fake({ok:false,reason:'guide_in_use'})
    const res=await reviewReplacementCandidate(ctx,f.admin,review())
    expect(res.ok).toBe(false)
    if(!res.ok) expect(res.error).toBe('guide_in_use')
  })
  it('logically withdraws a candidate without deleting a file or shipment',async()=>{
    const f=fake({ok:true,changed:true,row_version:3})
    const res=await withdrawReplacementCandidate(ctx,f.admin,{orderId,candidateId,expectedVersion:2})
    expect(res).toEqual({ok:true,status:200,body:{changed:true,row_version:3,activated:false}})
    expect(f.rpc).toHaveBeenCalledTimes(1)
    expect(f.rpc).toHaveBeenCalledWith('withdraw_shalom_voucher_replacement',expect.objectContaining({
      p_order:orderId,p_candidate:candidateId,p_expected_version:2,
    }))
  })
})
