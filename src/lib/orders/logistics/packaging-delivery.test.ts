import { describe, expect, it, vi } from 'vitest'

import { recordPackagingDeliveryFailure } from '@/lib/orders/logistics/packaging-delivery'

const db = (answer: unknown) => ({ rpc: vi.fn(async () => answer) })

describe('recordPackagingDeliveryFailure', () => {
  it('stores by account and wamid', async () => {
    const d = db({ error: null })
    expect(await recordPackagingDeliveryFailure(d as never, 'a', 'wamid.1')).toBe(true)
    expect(d.rpc).toHaveBeenCalledWith('record_packaging_delivery_failure', { p_account: 'a', p_wamid: 'wamid.1', p_code: null })
  })
  it('asks for a retry when the database fails, not when the function does not exist yet', async () => {
    expect(await recordPackagingDeliveryFailure(db({ error: { code: '57014' } }) as never, 'a', 'w')).toBe(false)
    expect(await recordPackagingDeliveryFailure(db({ error: { code: 'PGRST202' } }) as never, 'a', 'w')).toBe(true)
  })
})
