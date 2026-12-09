// Inbox "Pago pendiente" filter: real browser, Next, Auth, RLS, PostgREST and Realtime on a disposable Supabase. Synthetic data only.
import { test, expect } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import { admin, seed, login, url } from '../olva-fix01/common.mjs'

test.describe.configure({ mode: 'serial' })
const EVIDENCE = 'scripts/qa/inbox-payment-filter/evidence'
const must = async (request) => { const { data, error } = await request; if (error) throw new Error(JSON.stringify(error)); return data }
const HOUR = 3_600_000
const ids = {}
let phone = 51910000000

async function chat(account, owner, name, extra = {}) {
  phone += 1
  const contact = await must(admin.from('contacts').insert({ account_id: account, user_id: owner, phone: String(phone), name }).select('id').single())
  const row = await must(admin.from('conversations').insert({
    account_id: account, user_id: owner, contact_id: contact.id,
    last_message_text: 'Mensaje sintético', last_message_at: new Date().toISOString(), ...extra,
  }).select('id').single())
  ids[name] = row.id
  return row.id
}
const mark = (account, conversation, ttlMs = HOUR) => must(admin.from('commercial_payment_pending').upsert({
  account_id: account, conversation_id: conversation,
  sent_at: new Date(Date.now() - 2 * HOUR).toISOString(), expires_at: new Date(Date.now() + ttlMs).toISOString(),
}, { onConflict: 'account_id,conversation_id' }))

test.beforeAll(async () => {
  const { account, outAccount, sup, out } = seed
  // More chats than one API page (1,000), all newer than the old pending one.
  const filler = Array.from({ length: 1005 }, (_, i) => ({ account_id: account, user_id: sup, phone: String(51920000000 + i), name: `Relleno ${i}` }))
  const contacts = await must(admin.from('contacts').insert(filler).select('id'))
  await must(admin.from('conversations').insert(contacts.map((c, i) => ({
    account_id: account, user_id: sup, contact_id: c.id, last_message_text: 'relleno',
    last_message_at: new Date(Date.now() - HOUR - i * 1000).toISOString(),
  }))))
  await chat(account, sup, 'PP Antiguo', { last_message_at: new Date(Date.now() - 30 * 24 * HOUR).toISOString() })
  await chat(account, sup, 'PP Reciente')
  await chat(account, sup, 'PP Cerrado', { status: 'closed' })
  await chat(account, sup, 'PP Vencido')
  await chat(account, sup, 'SM Sin Marcador')
  await chat(outAccount, out, 'PP Otra Cuenta')
  for (const name of ['PP Antiguo', 'PP Reciente', 'PP Cerrado']) await mark(account, ids[name])
  await mark(account, ids['PP Vencido'], -HOUR)
  await mark(outAccount, ids['PP Otra Cuenta'])
})

const rows = (page) => page.locator('button.items-start')
const row = (page, name) => rows(page).filter({ hasText: name })
async function openInbox(browser, who, viewport, extra = {}) {
  const context = await browser.newContext({ baseURL: 'http://127.0.0.1:3100', viewport, locale: 'es-PE', ...extra })
  const page = await context.newPage()
  await login(page, seed.emails[who])
  await page.goto('/inbox')
  await expect(rows(page).first()).toBeVisible({ timeout: 60_000 })
  return page
}
async function choose(page, from, to) {
  await page.getByRole('button', { name: from, exact: true }).click()
  await page.getByRole('menuitem', { name: to, exact: true }).click()
}
const shownNames = async (page) => (await rows(page).allInnerTexts()).map((text) => text.match(/(PP [A-Za-zÁ-ú ]+?|SM Sin Marcador|Relleno \d+)(?=\n)/)?.[1] ?? text).sort()

for (const [label, viewport, extra] of [
  ['escritorio', { width: 1440, height: 900 }, {}],
  ['movil', { width: 390, height: 844 }, { isMobile: true, hasTouch: true, deviceScaleFactor: 2 }],
]) {
  test(`${label}: option below Cerradas, only active markers, beyond the first page, other filters intact`, async ({ browser }) => {
    const page = await openInbox(browser, 'comm', viewport, extra)
    // The old pending chat is outside the first page of the unfiltered Inbox.
    await expect(row(page, 'PP Reciente')).toBeVisible()
    await expect(row(page, 'PP Antiguo')).toHaveCount(0)

    await page.getByRole('button', { name: 'Todas', exact: true }).click()
    await expect(page.getByRole('menuitem')).toHaveText(['Todas', 'Sin leer', 'Necesita humano', 'Abiertas', 'Pendientes', 'Cerradas', 'Pago pendiente'])
    await page.screenshot({ path: `${EVIDENCE}/${label}-1-desplegable.png` })

    let conversationReads = 0
    page.on('request', (r) => { if (r.method() === 'GET' && r.url().includes('/rest/v1/conversations')) conversationReads += 1 })
    await page.getByRole('menuitem', { name: 'Pago pendiente', exact: true }).click()
    await expect(row(page, 'PP Antiguo')).toBeVisible()
    await expect(rows(page)).toHaveCount(3)
    expect(await shownNames(page)).toEqual(['PP Antiguo', 'PP Cerrado', 'PP Reciente'])
    expect(conversationReads).toBe(1)
    const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
    expect(overflow).toBeLessThanOrEqual(0)
    await page.screenshot({ path: `${EVIDENCE}/${label}-2-filtrado.png` })

    // Search combines with the filter, including a chat outside the first page.
    const search = page.getByRole('textbox', { name: 'Buscar conversaciones' })
    await search.fill('PP Antiguo')
    await expect(rows(page)).toHaveCount(1)
    await search.fill('SM Sin Marcador')
    await expect(page.getByText('No se encontraron conversaciones')).toBeVisible()
    await search.fill('')
    await expect(rows(page)).toHaveCount(3)

    await choose(page, 'Pago pendiente', 'Cerradas')
    await expect(rows(page)).toHaveCount(1)
    await expect(row(page, 'PP Cerrado')).toBeVisible()
    await choose(page, 'Cerradas', 'Todas')
    await expect(row(page, 'SM Sin Marcador')).toBeVisible()
    await expect(row(page, 'PP Antiguo')).toHaveCount(0)
    await page.context().close()
  })
}

test('removal, expiry, new marker and new message update the filtered list without reloading', async ({ browser }) => {
  const page = await openInbox(browser, 'comm', { width: 1440, height: 900 })
  await page.evaluate(() => { window.__noReload = true })
  await choose(page, 'Todas', 'Pago pendiente')
  await expect(rows(page)).toHaveCount(3)

  await must(admin.from('conversations').update({ last_message_text: 'Ya hice el pago', last_message_at: new Date().toISOString() }).eq('id', ids['PP Antiguo']))
  await expect(row(page, 'PP Antiguo')).toContainText('Ya hice el pago', { timeout: 30_000 })

  await must(admin.from('commercial_payment_pending').delete().eq('conversation_id', ids['PP Cerrado']))
  await expect(row(page, 'PP Cerrado')).toHaveCount(0, { timeout: 45_000 })

  await mark(seed.account, ids['PP Reciente'], 40_000)
  await expect(row(page, 'PP Reciente')).toHaveCount(0, { timeout: 90_000 })

  await mark(seed.account, ids['SM Sin Marcador'])
  await expect(row(page, 'SM Sin Marcador')).toBeVisible({ timeout: 45_000 })
  await expect(rows(page)).toHaveCount(2)
  expect(await page.evaluate(() => window.__noReload)).toBe(true)
  await page.screenshot({ path: `${EVIDENCE}/escritorio-3-actualizado.png` })
  await page.context().close()
})

test('account and role boundaries', async ({ browser }) => {
  const client = createClient(url, process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY, { auth: { persistSession: false } })
  await must(client.auth.signInWithPassword({ email: seed.emails.comm, password: seed.password }))
  const foreign = await must(client.from('commercial_payment_pending').select('conversation_id').eq('account_id', seed.outAccount))
  expect(foreign).toEqual([])

  const outsider = await openInbox(browser, 'out', { width: 1440, height: 900 })
  await choose(outsider, 'Todas', 'Pago pendiente')
  await expect(rows(outsider)).toHaveCount(1)
  await expect(row(outsider, 'PP Otra Cuenta')).toBeVisible()
  await outsider.context().close()

  const logistics = await browser.newContext({ baseURL: 'http://127.0.0.1:3100', viewport: { width: 1440, height: 900 } })
  const page = await logistics.newPage()
  await login(page, seed.emails.logi)
  await page.goto('/inbox')
  await page.getByRole('button', { name: 'Todas', exact: true }).click()
  await expect(page.getByRole('menuitem', { name: 'Cerradas', exact: true })).toBeVisible()
  await expect(page.getByRole('menuitem', { name: 'Pago pendiente', exact: true })).toHaveCount(0)
  await logistics.close()
})
