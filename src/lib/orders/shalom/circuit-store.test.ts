import { describe, expect, it, vi } from 'vitest'
import { acquireCircuit, protectedBatchLimit, reserveCircuitAttempt, saveCircuit } from './circuit-store'
import { initialCircuit } from './circuit-policy'
const NOW = new Date('2026-12-03T15:00:00Z')
const TOKEN = '00000000-0000-4000-8000-000000000001'
describe('H2 circuit store and time budget', () => {
  it('limits batches to the configured lease and 110s budget; incompatible 120s timeout fails closed', () => {
    expect(protectedBatchLimit(10,15000,600)).toBe(10)
    expect(protectedBatchLimit(10,30000,600)).toBe(10)
    expect(protectedBatchLimit(80,15000,600)).toBe(50)
    expect(protectedBatchLimit(10,15000,124)).toBe(5)
    expect(protectedBatchLimit(10,15000,125)).toBe(10)
    expect(protectedBatchLimit(5,120000,1500)).toBe(0)
    expect(protectedBatchLimit(10,10000,60)).toBe(3)
    expect(protectedBatchLimit(0,30000,600)).toBe(0)
  })
  it('rejects missing, malformed or oversized admission', async () => {
    for (const data of [null, [], {ok:true,token:TOKEN,budget:11,state:initialCircuit()}, {ok:true,token:TOKEN,budget:1,state:{}}]) {
      const admin = { rpc: vi.fn().mockResolvedValue({data,error:null}) }
      expect(await acquireCircuit(admin as never,NOW,10,false)).toEqual({ok:false,reason:'infrastructure'})
    }
  })
  it('requires confirmed reservation and state writes', async () => {
    const admin = { rpc: vi.fn().mockResolvedValue({data:true,error:null}) }
    const lease = { token:TOKEN,budget:1,state:initialCircuit() }
    expect(await reserveCircuitAttempt(admin as never,lease,35000)).toBe(true)
    expect(await saveCircuit(admin as never,lease,lease.state,true)).toBe(true)
    admin.rpc.mockResolvedValue({data:false,error:null})
    expect(await reserveCircuitAttempt(admin as never,lease,35000)).toBe(false)
    expect(await saveCircuit(admin as never,lease,lease.state,true)).toBe(false)
  })
})
