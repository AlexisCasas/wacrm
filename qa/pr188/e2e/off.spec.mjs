// After the documented rollback: the full list is back.
import { test } from '@playwright/test'
import { pair, identicalLists, sameAnswers } from './helpers.mjs'

for (const who of ['supervisor', 'logistica']) {
  test(`rollback restores the complete view (${who})`, async ({ browser }) => {
    const clients = await pair(browser, who)
    await identicalLists(clients, who)
    await sameAnswers(clients, who, true)
  })
}
