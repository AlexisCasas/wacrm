// CALL-ROUTE-01 in a real browser: real app + disposable Supabase, synthetic data, SIMULATED calls (the same database function the
// Meta webhook uses). Nobody answers: accepting would negotiate with Meta. Run by .github/workflows/call-routing-browser-qa.yml.
import { test, expect } from '@playwright/test'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/call-routing-browser/seed.json', 'utf8'))
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const sql = (text) => execFileSync('psql', [process.env.DB_URL, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const { chats } = seed

test.describe.configure({ mode: 'serial' })

let events = 0
function ring(chat, callId) {
  events += 1
  const key = createHash('sha256').update(`${callId}-${events}`).digest('hex')
  sql(`select public.whatsapp_call_event_apply('${seed.account}', '740434745820831', '${callId}', '${key}', 'connect', ${1800000000 + events},
       'USER_INITIATED', '${chat.phone}', '${chat.phone}', null, null, '${chat.customer}', 'offered', 'synthetic', 'offer', now() + interval '4 minutes', null, null, null)`)
  return sql(`select inbound_route || ' ' || coalesce(conversation_id::text, '-') from public.whatsapp_call_sessions where call_id = '${callId}'`)
}
const hangUp = () => sql(`update public.whatsapp_call_sessions set state = 'terminated' where account_id = '${seed.account}' and state <> 'terminated'`)

async function as(browser, who) {
  const context = await browser.newContext({ viewport: { width: 1600, height: 950 }, locale: 'es-PE' })
  const page = await context.newPage()
  // The panel asks Meta about call permission for Logistics/Supervisor: answer it here so nothing leaves the runner.
  await page.route('**/api/whatsapp/calls', async (route) => {
    if (route.request().method() === 'POST' && route.request().postData()?.includes('check_permission')) {
      return route.fulfill({ json: { permission: { status: 'temporary', canStartCall: false, canRequestPermission: false } } })
    }
    return route.continue()
  })
  await page.goto('/login')
  await page.locator('#email').fill(seed.users[who].email)
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 30_000 })
  await page.goto('/inbox')
  return page
}
const inList = (page, chat) => page.getByRole('button').filter({ hasText: chat.customer })
const banner = (page, chat) => page.getByRole('alert').filter({ hasText: chat.customer })
const openFromBanner = (page, chat) => banner(page, chat).getByRole('button', { name: 'Ver y contestar' }).click()
const post = (page, data) => page.request.post('/api/whatsapp/calls', { data, headers: { origin: new URL(page.url()).origin } })

async function expectRingingOnlyFor(recipient, other, chat) {
  await expect(banner(recipient, chat)).toBeVisible({ timeout: 30_000 })
  // several polls of the other profile's banner: it must never appear
  await other.waitForTimeout(8_000)
  await expect(banner(other, chat)).toHaveCount(0)
}
async function expectAnswerableChat(page, chat) {
  await openFromBanner(page, chat)
  await expect(page.getByText(`mensaje de ${chat.customer}`).first()).toBeVisible({ timeout: 30_000 })
  await expect(page.getByRole('button', { name: 'Aceptar', exact: true })).toBeVisible({ timeout: 30_000 })
  await expect(page.getByRole('button', { name: 'Rechazar', exact: true })).toBeVisible()
  // the customer's name stays readable in the chat header while the call rings
  const title = page.getByRole('heading', { level: 2, name: chat.customer })
  await expect(title).toBeVisible()
  expect(await title.evaluate((el) => el.scrollWidth <= el.clientWidth), 'customer name is cut in the header').toBe(true)
  // and neither call button is clipped or covered by the side panel: both edges of each button hit the button itself
  for (const name of ['Aceptar', 'Rechazar']) {
    const whole = await page.getByRole('button', { name, exact: true }).evaluate((el) => {
      const r = el.getBoundingClientRect()
      return [r.left + 3, r.right - 3].every((x) => el.contains(document.elementFromPoint(x, r.top + r.height / 2)))
    })
    expect(whole, `${name} is cut`).toBe(true)
  }
}
async function expectClaimRules(recipient, other, callId) {
  expect((await post(other, { action: 'claim', call_id: callId })).status()).toBe(403)
  expect((await post(recipient, { action: 'claim', call_id: callId })).status()).toBe(200)
  expect((await post(recipient, { action: 'release', call_id: callId })).status()).toBe(200)
}

test.afterEach(() => { hangUp() })

test('a customer without orders rings Commercial, not Logistics', async ({ browser }) => {
  const comm = await as(browser, 'comm')
  const logi = await as(browser, 'logi')
  const sup = await as(browser, 'sup')
  await expect(inList(comm, chats.noOrder).first()).toBeVisible({ timeout: 30_000 })
  expect(ring(chats.noOrder, 'wacid.qa-1')).toBe(`commercial ${chats.noOrder.conversation}`)
  await expectRingingOnlyFor(comm, logi, chats.noOrder)
  await expect(banner(sup, chats.noOrder)).toBeVisible()
  await comm.screenshot({ path: `${SHOTS}/01-commercial-banner.png` })
  await logi.screenshot({ path: `${SHOTS}/02-logistics-no-banner.png` })
  await expectAnswerableChat(comm, chats.noOrder)
  await comm.screenshot({ path: `${SHOTS}/03-commercial-can-answer.png` })
  await expectClaimRules(comm, logi, 'wacid.qa-1')
})

test('an active order rings Logistics, which gets the chat only during the call', async ({ browser }) => {
  const logi = await as(browser, 'logi')
  const comm = await as(browser, 'comm')
  await expect(inList(comm, chats.noOrder).first()).toBeVisible({ timeout: 30_000 })
  await expect(inList(logi, chats.finished).first()).toBeVisible({ timeout: 30_000 })
  await expect(inList(logi, chats.activeOrder)).toHaveCount(0)
  expect(ring(chats.activeOrder, 'wacid.qa-2')).toBe(`logistics ${chats.activeOrder.conversation}`)
  await expectRingingOnlyFor(logi, comm, chats.activeOrder)
  await logi.screenshot({ path: `${SHOTS}/04-logistics-banner.png` })
  await expectAnswerableChat(logi, chats.activeOrder)
  // the order panel next to the chat must load too, not only the messages
  await expect(logi.getByText('Producto sintetico').first()).toBeVisible({ timeout: 30_000 })
  await expect(logi.getByText('Preparación y voucher')).toBeVisible()
  await logi.waitForLoadState('networkidle')
  await expect(logi.getByText(/No se pudo|No se pudieron|Error al cargar/)).toHaveCount(0)
  await logi.screenshot({ path: `${SHOTS}/05-logistics-can-answer.png` })
  await expectClaimRules(logi, comm, 'wacid.qa-2')
  hangUp()
  await logi.goto('/inbox')
  await expect(inList(logi, chats.finished).first()).toBeVisible({ timeout: 30_000 })
  await expect(inList(logi, chats.activeOrder)).toHaveCount(0)
  await logi.screenshot({ path: `${SHOTS}/06-logistics-after-hang-up.png` })
})

test('no active order on a chat left in the logistics stage rings Commercial, which can open it', async ({ browser }) => {
  const comm = await as(browser, 'comm')
  const logi = await as(browser, 'logi')
  await expect(inList(comm, chats.noOrder).first()).toBeVisible({ timeout: 30_000 })
  await expect(inList(comm, chats.finished)).toHaveCount(0)
  expect(ring(chats.finished, 'wacid.qa-3')).toBe(`commercial ${chats.finished.conversation}`)
  await expectRingingOnlyFor(comm, logi, chats.finished)
  await expectAnswerableChat(comm, chats.finished)
  await comm.screenshot({ path: `${SHOTS}/07-commercial-temporary-chat.png` })
  await expectClaimRules(comm, logi, 'wacid.qa-3')
  hangUp()
  await comm.goto('/inbox')
  await expect(inList(comm, chats.noOrder).first()).toBeVisible({ timeout: 30_000 })
  await expect(inList(comm, chats.finished)).toHaveCount(0)
})

// Header on narrower screens and phones. Each size is measured twice: as shipped, and with the two header classes of this change
// removed in the page, so a problem that was already there can be told apart from one introduced here.
const SIZES = [[1440, 900], [1280, 800], [1024, 768], [768, 1024], [390, 844], [360, 740]]
const measure = (page, customer) => page.evaluate((name) => {
  const title = [...document.querySelectorAll('h2')].find((el) => el.textContent.trim() === name)
  const whole = (label) => {
    const el = [...document.querySelectorAll('button')].find((b) => b.textContent.trim() === label)
    if (!el) return false
    const r = el.getBoundingClientRect()
    return r.width > 0 && [r.left + 3, r.right - 3].every((x) => el.contains(document.elementFromPoint(x, r.top + r.height / 2)))
  }
  const header = title?.closest('.border-b')
  return {
    nameShownPct: title && title.scrollWidth ? Math.min(100, Math.round((title.clientWidth / title.scrollWidth) * 100)) : 0,
    accept: whole('Aceptar'),
    reject: whole('Rechazar'),
    headerHeight: header ? Math.round(header.getBoundingClientRect().height) : 0,
    threadWidth: header ? Math.round(header.getBoundingClientRect().width) : 0,
  }
}, customer)
const undoChange = (page) => page.evaluate(() => {
  for (const el of document.querySelectorAll('.shrink-0')) if (el.classList.contains('max-w-[55%]')) el.classList.remove('max-w-[55%]', 'shrink-0')
  for (const el of document.querySelectorAll('.border-b')) for (const c of [...el.classList]) if (c.startsWith('has-[[role=alert]]')) el.classList.remove(c)
  for (const el of document.querySelectorAll('[role=alert].flex-wrap')) if (el.querySelector('button')) el.classList.remove('flex-wrap', 'min-w-0')
})

for (const [who, key] of [['comm', 'noOrder'], ['logi', 'activeOrder']]) {
  test(`header widths for ${who}`, async ({ browser }) => {
    const chat = chats[key]
    const callId = `wacid.qa-w-${who}`
    expect(ring(chat, callId)).toContain(chat.conversation)
    for (const [width, height] of SIZES) {
      const page = await as(browser, who)
      await page.setViewportSize({ width, height })
      await openFromBanner(page, chat)
      await expect(page.locator('button', { hasText: 'Aceptar' })).toHaveCount(1, { timeout: 30_000 })
      await page.waitForTimeout(1_000)
      const after = await measure(page, chat.customer)
      await page.screenshot({ path: `${SHOTS}/w-${who}-${width}.png` })
      await undoChange(page)
      const before = await measure(page, chat.customer)
      await page.screenshot({ path: `${SHOTS}/w-${who}-${width}-before.png` })
      console.log(`WIDTH ${who} ${width}x${height} now=${JSON.stringify(after)} before=${JSON.stringify(before)}`)
      expect.soft([after.accept, after.reject], `${who} ${width}: call buttons`).toEqual([true, true])
      if (width <= 1024) expect.soft(after.nameShownPct, `${who} ${width}: name`).toBe(100)
      await page.context().close()
    }
  })
}

for (const [who, key, panelText] of [['logi', 'activeOrder', 'Producto sintetico'], ['comm', 'noOrder', 'Confirmar pedido'], ['sup', 'activeOrder', 'Confirmar pedido']]) {
  test(`at 1024 px ${who} keeps a usable chat and opens the side panel on top of it`, async ({ browser }) => {
    const chat = chats[key]
    expect(ring(chat, `wacid.qa-1024-${who}`)).toContain(chat.conversation)
    const page = await as(browser, who)
    await page.setViewportSize({ width: 1024, height: 768 })
    await openFromBanner(page, chat)
    await expect(page.getByRole('button', { name: 'Aceptar', exact: true })).toBeVisible({ timeout: 30_000 })
    await expect(page.getByText(panelText)).toHaveCount(0)
    const header = await measure(page, chat.customer)
    expect(header.threadWidth).toBeGreaterThan(400)
    expect(header.nameShownPct).toBe(100)
    await page.screenshot({ path: `${SHOTS}/08-${who}-1024.png` })
    await page.getByRole('button', { name: 'Mostrar panel de contacto' }).click()
    await expect(page.getByText(panelText).first()).toBeVisible({ timeout: 30_000 })
    await page.screenshot({ path: `${SHOTS}/09-${who}-1024-panel.png` })
    if (who === 'sup') {
      await page.getByRole('tab', { name: 'Logística' }).click()
      await expect(page.getByText('Preparación y voucher')).toBeVisible({ timeout: 30_000 })
      await expect(page.getByText('Producto sintetico').first()).toBeVisible()
      await page.screenshot({ path: `${SHOTS}/10-sup-1024-logistics-tab.png` })
    }
    await page.getByRole('button', { name: 'Ocultar panel de contacto' }).last().click() // the floating panel's own button
    await expect(page.getByText(panelText)).toHaveCount(0)
  })
}
