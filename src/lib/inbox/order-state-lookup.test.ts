import { describe, expect, it, vi } from 'vitest'

import {
  CHIP_BATCH_SIZE,
  canSeeOrderStates,
  chipMatchesFilters,
  fetchOrderChips,
  orderFilterRpcArgs,
  orderFiltersActive,
} from './order-state-lookup'

const client = (rpc: (name: string, args: Record<string, unknown>) => unknown) =>
  ({ rpc: (name: string, args: Record<string, unknown>) => rpc(name, args) }) as unknown as Parameters<typeof fetchOrderChips>[0]

describe('order state lookup (Inbox)', () => {
  it('orderFiltersActive: only when Estado or Cobranza is not "all"', () => {
    expect(orderFiltersActive('all', 'all')).toBe(false)
    expect(orderFiltersActive('in_transit', 'all')).toBe(true)
    expect(orderFiltersActive('all', 'paid')).toBe(true)
    expect(orderFiltersActive('finalized', 'balance')).toBe(true)
  })

  it('orderFilterRpcArgs: NULL means "no restriction on that axis" and the account is always the one passed in', () => {
    expect(orderFilterRpcArgs('acc', 'all', 'all')).toEqual({ p_account_id: 'acc', p_status: null, p_financial: null })
    expect(orderFilterRpcArgs('acc', 'at_destination', 'partially_paid')).toEqual({ p_account_id: 'acc', p_status: 'at_destination', p_financial: 'partially_paid' })
  })

  describe('chipMatchesFilters (same semantics as the SQL filter)', () => {
    const chip = (status: 'confirmed' | 'in_transit', financial: 'unpaid' | 'partially_paid' | 'paid' | null) => ({ status, financial })
    it('no chip never matches an active filter', () => {
      expect(chipMatchesFilters(undefined, 'all', 'paid')).toBe(false)
    })
    it('Estado only', () => {
      expect(chipMatchesFilters(chip('in_transit', null), 'in_transit', 'all')).toBe(true)
      expect(chipMatchesFilters(chip('confirmed', null), 'in_transit', 'all')).toBe(false)
    })
    it('Cobranza "Con saldo" = unpaid or partially paid; a chat with no financial row never matches a Cobranza filter', () => {
      expect(chipMatchesFilters(chip('confirmed', 'unpaid'), 'all', 'balance')).toBe(true)
      expect(chipMatchesFilters(chip('confirmed', 'partially_paid'), 'all', 'balance')).toBe(true)
      expect(chipMatchesFilters(chip('confirmed', 'paid'), 'all', 'balance')).toBe(false)
      expect(chipMatchesFilters(chip('confirmed', null), 'all', 'balance')).toBe(false)
      expect(chipMatchesFilters(chip('confirmed', null), 'all', 'unpaid')).toBe(false)
    })
    it('both filters must hold', () => {
      expect(chipMatchesFilters(chip('in_transit', 'paid'), 'in_transit', 'paid')).toBe(true)
      expect(chipMatchesFilters(chip('in_transit', 'unpaid'), 'in_transit', 'paid')).toBe(false)
      expect(chipMatchesFilters(chip('confirmed', 'paid'), 'in_transit', 'paid')).toBe(false)
    })
  })

  describe('canSeeOrderStates', () => {
    it('true only when the database says so', async () => {
      expect(await canSeeOrderStates(client(() => Promise.resolve({ data: true, error: null })), 'acc')).toBe(true)
      expect(await canSeeOrderStates(client(() => Promise.resolve({ data: false, error: null })), 'acc')).toBe(false)
      expect(await canSeeOrderStates(client(() => Promise.resolve({ data: null, error: { message: 'x' } })), 'acc')).toBe(false)
    })
    it('asks about the given account', async () => {
      const rpc = vi.fn(() => Promise.resolve({ data: true, error: null }))
      await canSeeOrderStates(client(rpc), 'acc-9')
      expect(rpc).toHaveBeenCalledWith('order_logistics_access', { p_account_id: 'acc-9' })
    })
  })

  describe('fetchOrderChips', () => {
    it('is ONE request for the conversations on screen, not one per chat', async () => {
      const rpc = vi.fn(() => Promise.resolve({ data: [{ conversation_id: 'c1', ui_status: 'at_destination', financial_status: 'partially_paid' }], error: null }))
      const ids = Array.from({ length: 300 }, (_, i) => `c${i + 1}`)
      const chips = await fetchOrderChips(client(rpc), 'acc', ids)
      expect(rpc).toHaveBeenCalledTimes(1)
      expect(rpc).toHaveBeenCalledWith('inbox_conversation_order_states', { p_account_id: 'acc', p_conversation_ids: ids })
      expect(chips.get('c1')).toEqual({ status: 'at_destination', financial: 'partially_paid' })
      expect(chips.size).toBe(1)
    })

    it('1000 conversations = 2 requests (batches of 500)', async () => {
      const rpc = vi.fn(() => Promise.resolve({ data: [], error: null }))
      await fetchOrderChips(client(rpc), 'acc', Array.from({ length: 1000 }, (_, i) => `c${i}`))
      expect(CHIP_BATCH_SIZE).toBe(500)
      expect(rpc).toHaveBeenCalledTimes(2)
    })

    it('no conversations = no request', async () => {
      const rpc = vi.fn()
      expect((await fetchOrderChips(client(rpc), 'acc', [])).size).toBe(0)
      expect(rpc).not.toHaveBeenCalled()
    })

    it('chats without a confirmed order are simply absent; unknown states are ignored; a missing financial row is null', async () => {
      const rpc = vi.fn(() =>
        Promise.resolve({
          data: [
            { conversation_id: 'a', ui_status: 'confirmed', financial_status: null },
            { conversation_id: 'b', ui_status: 'acknowledged', financial_status: 'paid' },
            { conversation_id: 'c', ui_status: 'finalized', financial_status: 'weird' },
          ],
          error: null,
        }),
      )
      const chips = await fetchOrderChips(client(rpc), 'acc', ['a', 'b', 'c', 'd'])
      expect(chips.get('a')).toEqual({ status: 'confirmed', financial: null })
      expect(chips.has('b')).toBe(false)
      expect(chips.get('c')).toEqual({ status: 'finalized', financial: null })
      expect(chips.has('d')).toBe(false)
    })

    it('a database error is thrown (the caller keeps what it already shows)', async () => {
      await expect(fetchOrderChips(client(() => Promise.resolve({ data: null, error: { message: 'boom' } })), 'acc', ['a'])).rejects.toBeTruthy()
    })
  })
})
