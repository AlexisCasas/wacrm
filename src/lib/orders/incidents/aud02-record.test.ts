import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'
import { maybeRecordAud02Incident } from './aud02-record'

const ACCOUNT = '11111111-1111-4111-8111-111111111111'
const ACTOR = '22222222-2222-4222-8222-222222222222'
const DOCUMENT = '33333333-3333-4333-8333-333333333333'
const evidence = { reason:'ambiguous' as const, candidate_count:2,
  candidates: [
    { order_id:'order-one', matched_signals:['dni' as const] },
    { order_id:'order-two', matched_signals:['phone' as const] },
  ],
}
const valid = {id:DOCUMENT,kind:'voucher',status:'pending_review',association:'pending',order_id:null,ocr_status:'done'}
function mock(options: {enabled?: boolean; document?: object | null; lookupError?: boolean; rpcError?: boolean} = {}) {
  const calls: string[] = []
  const from = vi.fn((table: string) => {
    calls.push(table)
    const value = table === 'logistics_incident_settings'
      ? {data: {enabled:options.enabled ?? false},error:null}
      : {data: options.document === undefined ? valid : options.document,error: options.lookupError ? {code:'57014'} : null}
    const chain = {
      select: () => chain, eq: () => chain,
      maybeSingle: async () => value,
    }
    return chain
  })
  const rpc = vi.fn(async (_name: string, _args: Record<string, unknown>) => ({data:{ok:true},error:options.rpcError ? {code:'42501'} : null}))
  return {db:{from,rpc} as unknown as SupabaseClient,calls,rpc}
}
const context = {accountId:ACCOUNT,userId:ACTOR}
describe('F3-01B AUD-02 optional incident registration', () => {
  it('is inert while F3 incident settings are OFF, without reading the voucher or calling RPC', async () => {
    const m=mock()
    expect(await maybeRecordAud02Incident(m.db,context,DOCUMENT,evidence)).toBe('disabled')
    expect(m.calls).toEqual(['logistics_incident_settings'])
    expect(m.rpc).not.toHaveBeenCalled()
  })
  it('records only a reference and sanitized summary with authenticated account and actor', async () => {
    const m=mock({enabled:true})
    expect(await maybeRecordAud02Incident(m.db,context,DOCUMENT,evidence)).toBe('recorded')
    expect(m.rpc).toHaveBeenCalledWith('create_logistics_incident', expect.objectContaining({
      p_account:ACCOUNT,p_actor:ACTOR,p_type:'AUD-02',p_subject_kind:'document',
      p_subject_id:DOCUMENT,
      p_request_key:`aud02:${DOCUMENT}:${ACTOR}`,
    }))
    const args=m.rpc.mock.calls[0][1] as Record<string,unknown>
    const serialized=JSON.stringify(args)
    for(const secret of ['order-one','order-two','12345678','51900000001']) expect(serialized).not.toContain(secret)
  })
  it('refuses a stale or already-associated voucher', async () => {
    const m=mock({enabled:true,document:{...valid,association:'manual',order_id:'order-one'}})
    expect(await maybeRecordAud02Incident(m.db,context,DOCUMENT,evidence)).toBe('stale')
    expect(m.rpc).not.toHaveBeenCalled()
  })
  it('fails closed on missing source or query error', async () => {
    for(const options of [{enabled:true,document:null},{enabled:true,lookupError:true}]) {
      const m=mock(options)
      expect(await maybeRecordAud02Incident(m.db,context,DOCUMENT,evidence)).toBe('error')
      expect(m.rpc).not.toHaveBeenCalled()
    }
  })
  it('does not declare recorded when the actor lacks permission or the RPC fails', async () => {
    const m=mock({enabled:true,rpcError:true})
    expect(await maybeRecordAud02Incident(m.db,context,DOCUMENT,evidence)).toBe('error')
  })
})
