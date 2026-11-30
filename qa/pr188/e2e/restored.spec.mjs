import { test, expect } from '@playwright/test'
import { pair, note, oracle, walk } from './helpers.mjs'

test('after the final rollback every order, including the operated hidden ones, is listed again', async ({ browser }) => {
  const { cand, base } = await pair(browser, 'supervisor')
  const all = oracle()
  expect((await walk(cand, {})).ids).toEqual(all)
  expect((await walk(base, {})).ids).toEqual(all)
  note(`full list restored: ${all.length} orders`)
})
