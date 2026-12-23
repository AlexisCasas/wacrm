import { describe, expect, it, vi } from 'vitest'
import { assignCampaignSeller, retryCampaignAssignments } from './campaign-seller'

const client = (rpc: ReturnType<typeof vi.fn>) => ({ rpc }) as never
const args = { accountId: 'acc', conversationId: 'conv' }

describe('assignCampaignSeller', () => {
  it('passes the ad of an ad click to the database', async () => {
    const rpc = vi.fn().mockResolvedValue({ error: null })
    await assignCampaignSeller(client(rpc), { ...args, referral: { source_type: 'ad', source_id: '1000001' } })
    expect(rpc).toHaveBeenCalledWith('assign_conversation_from_campaign', { p_account: 'acc', p_conversation: 'conv', p_ad_id: '1000001' })
  })

  it('does nothing for an organic post or a message without an ad', async () => {
    const rpc = vi.fn()
    await assignCampaignSeller(client(rpc), { ...args, referral: { source_type: 'post', source_id: '1000001' } })
    await assignCampaignSeller(client(rpc), { ...args, referral: undefined })
    expect(rpc).not.toHaveBeenCalled()
  })

  it('never throws', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {})
    const rpc = vi.fn().mockRejectedValue(new Error('down'))
    await expect(assignCampaignSeller(client(rpc), { ...args, referral: { source_type: 'ad', source_id: '1' } })).resolves.toBeUndefined()
    await expect(retryCampaignAssignments(client(rpc))).resolves.toBe(0)
  })
})
