// «Detener seguimiento», the held-message notice and the flow role option, in a real browser against the real app and a
// disposable Supabase (synthetic data, no WhatsApp). Run by .github/workflows/flow-lanes-browser-qa.yml.
import { test, expect } from '@playwright/test'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/lanes-browser/seed.json', 'utf8'))
const sql = (text) => execFileSync('psql', [process.env.DB_URL, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const runState = () => sql(`select status || '/' || coalesce(end_reason, '') from public.flow_runs where contact_id = '${seed.contact}'`)

test.describe.configure({ mode: 'serial' })

async function as(browser, who) {
  const context = await browser.newContext({ viewport: { width: 1600, height: 950 }, locale: 'es-PE' })
  const page = await context.newPage()
  await page.goto('/login')
  await page.locator('#email').fill(seed.users[who].email)
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 30_000 })
  return page
}
const call = (page, method, path, body) => page.evaluate(async ([m, p, b]) => {
  const r = await fetch(p, { method: m, cache: 'no-store', ...(b ? { headers: { 'content-type': 'application/json' }, body: JSON.stringify(b) } : {}) })
  return { status: r.status, body: await r.json().catch(() => ({})) }
}, [method, path, body])
const api = `/api/contacts/${seed.contact}/follow-up`
const stopButton = (page) => page.getByRole('button', { name: 'Detener seguimiento' })

test('a viewer sees no button and cannot stop or classify', async ({ browser }) => {
  const page = await as(browser, 'viewer')
  await page.goto(`/inbox?c=${seed.conversation}`)
  await expect(page.getByText('Cliente QA').first()).toBeVisible({ timeout: 30_000 })
  await expect(stopButton(page)).toHaveCount(0)
  expect((await call(page, 'POST', api)).status).toBe(403)
  expect((await call(page, 'PUT', `/api/flows/${seed.flow}/followup-role`, { paymentReminder: true })).status).toBe(403)
  expect(runState()).toBe('active/')
})

test('another account cannot see or stop it', async ({ browser }) => {
  const page = await as(browser, 'other')
  expect((await call(page, 'GET', api)).status).toBe(404)
  expect((await call(page, 'POST', api)).status).toBe(404)
  expect((await call(page, 'GET', `/api/flows/${seed.flow}/followup-role`)).status).toBe(404)
  expect(runState()).toBe('active/')
})

test('an agent marks the held message as seen and stops the follow-up', async ({ browser }) => {
  const page = await as(browser, 'agent')
  await page.goto(`/inbox?c=${seed.conversation}`)
  const held = page.getByRole('button', { name: /1 por revisar/ })
  await expect(held).toBeVisible({ timeout: 30_000 })
  await held.click()
  await expect(held).toHaveCount(0)
  // seen, not erased: the reason stays on record with who saw it
  expect(sql(`select state || '/' || review_reason || '/' || (reviewed_at is not null and reviewed_by is not null)::text from public.flow_inbound_queue where message_wamid = 'wamid.qa.held'`)).toBe('review/ai_outcome_unknown/true')
  await stopButton(page).click()
  await expect(page.getByText('Seguimiento detenido')).toBeVisible()
  await expect(stopButton(page)).toHaveCount(0)
  expect(runState()).toBe('paused_by_agent/followup_stopped')
  await page.reload()
  await expect(page.getByText('Cliente QA').first()).toBeVisible({ timeout: 30_000 })
  await expect(stopButton(page)).toHaveCount(0)
})

test('an agent stops a payment reminder with its own button', async ({ browser }) => {
  const page = await as(browser, 'agent')
  await page.goto(`/inbox?c=${seed.conversation2}`)
  const button = page.getByRole('button', { name: 'Detener recordatorio' })
  await expect(button).toBeVisible({ timeout: 30_000 })
  await expect(stopButton(page)).toHaveCount(0)
  await button.click()
  await expect(page.getByText('Recordatorio de pago detenido')).toBeVisible()
  await expect(button).toHaveCount(0)
  expect(sql(`select status || '/' || end_reason from public.flow_runs where contact_id = '${seed.contact2}'`)).toBe('paused_by_agent/reminder_stopped')
})

test('the flow editor shows the automatic class and saves the payment reminder mark', async ({ browser }) => {
  const page = await as(browser, 'agent')
  await page.goto(`/flows/${seed.flow}`)
  await expect(page.getByText('Carriles: clasificado como producto')).toBeVisible({ timeout: 30_000 })
  const box = page.getByRole('checkbox', { name: /Recordatorio de pago/ })
  await expect(box).not.toBeChecked()
  await box.click() // controlled by the server's answer: it changes once saved
  await expect(box).toBeChecked()
  await expect.poll(() => sql(`select count(*) from public.flow_followup_roles where flow_id = '${seed.flow}'`)).toBe('1')
  await page.reload()
  await expect(box).toBeChecked({ timeout: 30_000 })
  await box.click()
  await expect(box).not.toBeChecked()
  await expect.poll(() => sql(`select count(*) from public.flow_followup_roles where flow_id = '${seed.flow}'`)).toBe('0')
})
