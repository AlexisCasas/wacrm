import { describe, expect, it } from 'vitest'
import { declaredTime, isSnapshot, parseCloseIntent } from './contract'
const valid = {request_key:'11111111-1111-4111-8111-111111111111',total:'150.00',paid:'30.00',version:1,confirm_collected:true,declared_paid_at:'2020-01-02T12:00:00-05:00'}
describe('FIN-05 request and display contract',()=>{
 it('preserves exact money, declared Peru time and request key',()=>{
  expect(parseCloseIntent(valid)).toEqual(valid)
  expect(declaredTime('2020-01-02T12:00')).toBe(valid.declared_paid_at)
  expect(parseCloseIntent({...valid,confirm_collected:false,declared_paid_at:null})).not.toBeNull()
 })
 it('rejects additional actor/account/amount fields, invalid values and impossible dates',()=>{
  for(const v of [{...valid,p_actor:'other'},{...valid,amount:'1.00'},{...valid,total:150},{...valid,paid:'30.0'},{...valid,version:0},{...valid,declared_paid_at:'2020-02-31T12:00:00-05:00'},{...valid,declared_paid_at:'2099-01-01T00:00:00-05:00'}])expect(parseCloseIntent(v)).toBeNull()
 })
 it('rejects missing or malformed server snapshots',()=>{
  expect(isSnapshot({ok:true,total:'150.00',paid:'30.00',balance:'120.00',currency:'PEN',version:1})).toBe(true)
  expect(isSnapshot({ok:true,total:150,paid:'30.00',balance:'120.00',currency:'PEN',version:1})).toBe(false)
 })
})
