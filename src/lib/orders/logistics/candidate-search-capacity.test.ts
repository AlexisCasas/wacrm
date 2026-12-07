import { describe, expect, it } from 'vitest'
import { advancedOrderIds, isCandidateSearchComplete, MAX_MATCH_CANDIDATES } from './candidate-search-capacity'

describe('AUD-02: incomplete candidate pages must never permit automatic association', () => {
  it('allows only known complete pages inside the configured upper bound', () => {
    expect(MAX_MATCH_CANDIDATES).toBe(50)
    for (const n of [0, 1, 2, 49, 50]) expect(isCandidateSearchComplete(n)).toBe(true)
  })
  it('fails closed on an extra record or malformed row count', () => {
    for (const n of [51, 52, 100, -1, 1.5, Number.NaN, Infinity]) {
      expect(isCandidateSearchComplete(n)).toBe(false)
    }
  })
})

describe('AUD-02: never infer order eligibility from a failed logistics status lookup', () => {
  it('excludes orders already past pending voucher without changing existing matching policy', () => {
    const advanced = advancedOrderIds([
      {order_id:'order-1',status:'pending_voucher'},
      {order_id:'order-2',status:'packing'},
      {order_id:'order-3',status:'ready_for_dispatch'},
    ],null)
    expect([...advanced].sort()).toEqual(['order-2','order-3'])
    expect(advancedOrderIds([],null).size).toBe(0)
  })
  it('fails closed for PostgREST errors or absent results', () => {
    expect(() => advancedOrderIds([], {code:'57014',message:'statement timeout'})).toThrow('logistics_status_lookup_failed')
    expect(() => advancedOrderIds(null,null)).toThrow('logistics_status_lookup_failed')
  })
  it('rejects corrupt logistic row shapes rather than treating them as pending', () => {
    expect(() => advancedOrderIds([{order_id:'order-1',status:''}],null)).toThrow('invalid_logistics_status_result')
    expect(() => advancedOrderIds([{order_id:'',status:'packing'}],null)).toThrow('invalid_logistics_status_result')
  })
})
