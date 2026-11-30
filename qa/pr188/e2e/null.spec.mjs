// Column added, no cutoff anywhere: the candidate behaves exactly like production.
import { test, expect } from '@playwright/test'
import { pair, note, identicalLists, sameAnswers } from './helpers.mjs'

test('PostgREST picks the new column up by itself', async ({ browser }) => {
  const { cand } = await pair(browser, 'supervisor')
  await expect.poll(async () => (await cand.get('/api/orders/confirmed?limit=1')).status, { timeout: 60_000 }).toBe(200)
  note('candidate answers 200 after the migration without a manual schema reload')
})

for (const who of ['supervisor', 'logistica']) {
  test(`NULL cutoff, ${who}: lists and operational endpoints identical`, async ({ browser }) => {
    const clients = await pair(browser, who)
    await identicalLists(clients, who)
    await sameAnswers(clients, who, true)
  })
}
