import type { SupabaseClient } from '@supabase/supabase-js'
import { describe, expect, it, vi } from 'vitest'
import { processBulkDocument, searchPendingOrders } from './bulk'
import { MAX_MATCH_CANDIDATES } from './candidate-search-capacity'

const ACCOUNT = '11111111-1111-4111-8111-111111111111'
const ACTOR = '22222222-2222-4222-8222-222222222222'
const DOCUMENT = '33333333-3333-4333-8333-333333333333'
const orderId = (i: number) => '44444444-4444-4444-8444-' + i.toString().padStart(12,'0')
const fields = {
  dni: { value: '12345678', confidence: 0.95 },
  phone: { value: '51900000001', confidence: 0.95 },
}
const document = {
  id: DOCUMENT, kind: 'voucher', status: 'pending_review', association: 'pending',
  order_id: null, ocr_status: 'done', ocr_result: { fields },
}
type RecordRow = Record<string, unknown>
type TableResponse = { data: RecordRow[] | RecordRow | null; error: { code: string; message: string } | null }

/** PostgREST's chainable query builder, with awaited response or maybeSingle(). */
function query(response: TableResponse) {
  const builder = {
    select: () => builder,
    eq: () => builder,
    or: () => builder,
    order: () => builder,
    limit: () => builder,
    in: () => builder,
    maybeSingle: async () => response,
    then: (ok: (v: TableResponse) => unknown, err?: (e: unknown) => unknown) =>
      Promise.resolve(response).then(ok, err),
  }
  return builder
}
function fakeDb(opts: { orders?: RecordRow[]; logistics?: TableResponse; orderError?: TableResponse['error'] } = {}) {
  const from = vi.fn((table: string) => {
    if (table === 'order_documents') return query({ data: document, error: null })
    if (table === 'order_confirmations') return query({data: opts.orders ?? [],error: opts.orderError ?? null})
    if (table === 'order_logistics') return query(opts.logistics ?? { data: [],error: null })
    throw new Error('Unexpected table: ' + table)
  })
  const rpc = vi.fn(async () => ({data: {ok: true}, error: null}))
  return {db: {from,rpc} as unknown as SupabaseClient, rpc, from}
}
const deps = {provider: {name:'unused-ocr', extract: vi.fn(async () => { throw new Error('OCR must not run') })}}
const ctx = {accountId: ACCOUNT,userId: ACTOR}

describe('AUD-02: end-to-end bulk matching service guards (mock PostgREST)', () => {
  it('never invokes association RPC when the status lookup returns an error', async () => {
    const {db,rpc} = fakeDb({
      orders: [{id:orderId(1),dni:'12345678',phone:'51900000001'}],
      logistics: {data:null,error:{code:'57014',message:'query timed out'}},
    })
    await expect(processBulkDocument(ctx,db,deps,DOCUMENT)).resolves.toEqual({
      ok:false,status:500,error:'internal_error',
    })
    expect(rpc).not.toHaveBeenCalled()
    expect(deps.provider.extract).not.toHaveBeenCalled()
  })

  it('never invokes association RPC when status response is missing', async () => {
    const {db,rpc} = fakeDb({
      orders: [{id:orderId(1),dni:'12345678',phone:'51900000001'}],
      logistics: {data:null,error:null},
    })
    const result = await processBulkDocument(ctx,db,deps,DOCUMENT)
    expect(result).toMatchObject({ok:false,status:500,error:'internal_error'})
    expect(rpc).not.toHaveBeenCalled()
  })

  it('refuses automatic association when a page contains more than the candidate maximum', async () => {
    const {db,rpc,from} = fakeDb({
      orders: Array.from({length:MAX_MATCH_CANDIDATES+1},(_,i) => ({
        id:orderId(i+1),dni:'12345678',phone:'51900000001',
      })),
    })
    const result = await processBulkDocument(ctx,db,deps,DOCUMENT)
    expect(result).toEqual({
      ok:true,status:200,body:{
        outcome:'pending',reason:'association_refused',ocr_error_code:null,candidates:[],
      },
    })
    expect(from.mock.calls.map(c=>c[0])).toEqual(['order_documents','order_confirmations'])
    expect(rpc).not.toHaveBeenCalled()
  })

  it('still auto-associates a genuinely unique eligible order when all status checks succeed', async () => {
    const {db,rpc} = fakeDb({
      orders: [{id:orderId(1),dni:'12345678',phone:'51900000001'}],
      logistics: {data:[],error:null},
    })
    const result = await processBulkDocument(ctx,db,deps,DOCUMENT)
    expect(result).toMatchObject({ok:true,body:{outcome:'associated',order_id:orderId(1)}})
    expect(rpc).toHaveBeenCalledTimes(1)
    expect(rpc).toHaveBeenCalledWith('associate_order_document',expect.objectContaining({
      p_account:ACCOUNT,p_actor:ACTOR,p_doc:DOCUMENT,p_order:orderId(1),p_method:'auto',
    }))
  })

  it('never auto-associates if the matching order already advanced past pending_voucher', async () => {
    const {db,rpc} = fakeDb({
      orders: [{id:orderId(1),dni:'12345678',phone:'51900000001'}],
      logistics: {data:[{order_id:orderId(1),status:'packing'}],error:null},
    })
    const result = await processBulkDocument(ctx,db,deps,DOCUMENT)
    expect(result).toMatchObject({ok:true,body:{outcome:'pending',reason:'no_candidates'}})
    expect(rpc).not.toHaveBeenCalled()
  })
})
