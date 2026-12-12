// VRQ-15 · each server gate on its own. VR_GATES names what the running server has.
import { test, expect } from '@playwright/test'
import { actor, accountSetup, mkOrder, validateV1, stage, action, preview, anonymousId } from './lib.mjs'

const gates = process.env.VR_GATES

test(`VRQ-15 partial server gates (${gates})`, async ({ browser }) => {
  await accountSetup()
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('VR Gates')
  await validateV1(sup.page, id)
  const p = await preview(sup.page, id)
  const error = async (r) => { expect(r.status()).toBe(404); return (await r.json()).error }
  if (gates === 'preview') {
    expect(p.staging_enabled).toBe(false)
    expect(await error(await stage(sup.page, id))).toBe('feature_disabled')
    expect(await error(await action(sup.page, id, anonymousId(), { action: 'activate' }))).toBe('feature_disabled')
  } else if (gates === 'preview-write') {
    expect(p.staging_enabled).toBe(true)
    expect(p.activation_enabled).toBe(false)
    expect(await error(await action(sup.page, id, anonymousId(), { action: 'activate' }))).toBe('activation_disabled')
    expect(await error(await action(sup.page, id, anonymousId(), { action: 'authorize_destination' }))).toBe('destination_change_disabled')
  } else {
    expect(await error(await action(sup.page, id, anonymousId(), { action: 'authorize_destination' }))).toBe('destination_change_disabled')
  }
})
