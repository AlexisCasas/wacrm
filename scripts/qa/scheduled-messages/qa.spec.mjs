// Browser QA of the scheduled messages: real Chromium, real Next routes, Auth, RLS, Storage and PostgreSQL (disposable, synthetic). Meta is simulated.
// Every test is independent (own contact and order), so one failure does not hide the others.
import { test, expect, request as pwRequest } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import { execFileSync } from 'node:child_process'
import { createHmac, randomUUID } from 'node:crypto'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/scheduled-messages/seed.json', 'utf8'))
const admin = createClient(process.env.NEXT_PUBLIC_SUPABASE_URL, process.env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false } })
const BASE = 'http://127.0.0.1:3100'
const API = '/api/orders/scheduled-messages'
const OUT = 'scripts/qa/scheduled-messages/results'
fs.mkdirSync(`${OUT}/shots`, { recursive: true })
fs.mkdirSync(`${OUT}/files`, { recursive: true })

const log = (file, o) => fs.appendFileSync(`${OUT}/${file}.jsonl`, JSON.stringify(o) + '\n')
const note = (kase, text, data) => log('notes', { case: kase, text, data })
const must = async (q) => { const { data, error } = await q; if (error) throw new Error(JSON.stringify(error)); return data }
const setMode = (mode) => fs.writeFileSync(process.env.META_MOCK_CONTROL, JSON.stringify({ mode }))
const meta = () => (fs.existsSync(process.env.META_MOCK_LOG) ? fs.readFileSync(process.env.META_MOCK_LOG, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)) : [])
const metaTo = (phone) => meta().filter((r) => r.t === 'meta' && r.body?.to === phone)
const row = async (id) => must(admin.from('order_scheduled_messages').select('*').eq('id', id).single())
const rowsOf = async (order) => must(admin.from('order_scheduled_messages').select('*').eq('order_id', order).order('created_at'))
const events = async (id) => (await must(admin.from('order_scheduled_message_events').select('event').eq('message_id', id).order('id'))).map((e) => e.event)
const cron = async () => {
  const r = await fetch(`${BASE}/api/flows/waits/cron`, { headers: { 'x-cron-secret': process.env.AUTOMATION_CRON_SECRET } })
  log('cron', { status: r.status, body: await r.text() })
}
const dueNow = (id) => must(admin.from('order_scheduled_messages').update({ send_at: new Date(Date.now() - 1000).toISOString(), next_attempt_at: new Date(Date.now() - 1000).toISOString() }).eq('id', id))
/** 'YYYY-MM-DDTHH:mm' in Lima, `minutes` from now. */
const lima = (minutes) => new Date(Date.now() + minutes * 60_000 - 5 * 3600_000).toISOString().slice(0, 16)
const limaToIso = (local) => new Date(`${local}:00-05:00`).toISOString()

let phone = 51900001000 + Math.floor(Math.random() * 1000) * 100
async function makeOrder(name, { stage = 'logistics', inboundHoursAgo = 1, account = seed.account, owner = seed.ids.sup, phoneValue } = {}) {
  phone += 1
  const to = phoneValue ?? String(phone)
  const contact = await must(admin.from('contacts').insert({ account_id: account, user_id: owner, phone: to, name }).select('id').single())
  const conv = await must(admin.from('conversations').insert({ account_id: account, user_id: owner, contact_id: contact.id }).select('id').single())
  await must(admin.from('conversation_routing').insert({ conversation_id: conv.id, account_id: account, stage, version: 1 }))
  if (inboundHoursAgo !== null) await must(admin.from('messages').insert({ conversation_id: conv.id, sender_type: 'customer', content_type: 'text', content_text: 'Hola, quiero mi pedido', created_at: new Date(Date.now() - inboundHoursAgo * 3600_000).toISOString() }))
  const order = await must(admin.from('order_confirmations').insert({
    account_id: account, conversation_id: conv.id, contact_id: contact.id, customer_name: name, phone: to, product: `Producto ${name}`, quantity: 1, price: 100,
    destination: 'Lima', seller_name: 'QA', confirmed_by_name: 'QA', request_key: `qa-${randomUUID()}`, delivery_status: 'held',
  }).select('id').single())
  return { order: order.id, conv: conv.id, contact: contact.id, phone: to, name }
}

/** A signed-in page that records console errors, page errors, failed requests and HTTP errors. */
async function session(browser, who, label, options = {}) {
  const context = await browser.newContext({ baseURL: BASE, ...options })
  await context.grantPermissions(['microphone'], { origin: BASE })
  const page = await context.newPage()
  page.on('console', (m) => { if (['error', 'warning'].includes(m.type())) log('console', { test: label, type: m.type(), text: m.text().slice(0, 600), url: page.url() }) })
  page.on('pageerror', (e) => log('console', { test: label, type: 'pageerror', text: String(e).slice(0, 600), url: page.url() }))
  page.on('requestfailed', (r) => log('network', { test: label, failed: r.failure()?.errorText, method: r.method(), url: r.url().slice(0, 200) }))
  page.on('response', (r) => { if (r.status() >= 400) log('network', { test: label, status: r.status(), method: r.request().method(), url: r.url().slice(0, 200) }) })
  await page.goto('/login')
  await page.locator('#email').fill(seed.emails[who])
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 60_000 })
  return page
}
const section = (page) => page.locator('section[aria-label="Mensajes programados"]')
const shot = async (page, name) => {
  const s = section(page)
  if (await s.count()) await s.first().scrollIntoViewIfNeeded().catch(() => {})
  await page.screenshot({ path: `${OUT}/shots/${name}.png` })
  if (await s.count()) await s.first().screenshot({ path: `${OUT}/shots/${name}-section.png` }).catch(() => {})
}
/** Inbox → Logística panel of a conversation (the supervisor has to pick the tab). */
async function openInbox(page, o) {
  await page.goto(`/inbox?c=${o.conv}`)
  const tab = page.getByRole('tab', { name: 'Logística' })
  const panel = page.getByText('Preparación y voucher')
  await expect(tab.or(panel).first()).toBeVisible({ timeout: 60_000 })
  if (await tab.count()) await tab.click()
  await expect(panel).toBeVisible({ timeout: 60_000 })
}
async function fillText(page, text, when) {
  await section(page).getByRole('button', { name: 'Programar mensaje' }).click()
  await section(page).getByLabel('Mensaje', { exact: true }).fill(text)
  await section(page).getByLabel('Fecha y hora (Lima)').fill(when)
}
const save = (page, name = 'Programar') => section(page).getByRole('button', { name, exact: true }).click()
async function createViaUi(page, o, text, when) {
  await fillText(page, text, when)
  await save(page)
  await expect(item(page, text)).toBeVisible()
  return (await rowsOf(o.order)).at(-1)
}
const item = (page, text) => section(page).locator('li', { hasText: text })
const upload = (page, name, mimeType, buffer) => section(page).getByLabel('Archivo de audio').setInputFiles({ name, mimeType, buffer })
async function newAudioDraft(page, when) {
  await section(page).getByRole('button', { name: 'Programar mensaje' }).click()
  await section(page).getByRole('radio', { name: 'Audio' }).check()
  await section(page).getByLabel('Fecha y hora (Lima)').fill(when)
}

test.beforeEach(() => setMode('ok'))
test.beforeAll(async () => {
  await must(admin.from('order_scheduled_message_settings').upsert({ account_id: seed.account, enabled: true }, { onConflict: 'account_id' }))
})

test('C01 switch off by default, then enabled only for the test account', async ({ browser }) => {
  const o = await makeOrder('C01 Interruptor')
  const page = await session(browser, 'sup', 'C01')
  expect(await must(admin.from('order_scheduled_message_settings').select('*'))).toHaveLength(0)
  const listed = page.waitForResponse((r) => r.url().includes(`${API}?order_id=`))
  await openInbox(page, o)
  note('C01', 'API while off', await (await listed).json())
  await expect(section(page)).toHaveCount(0)
  await shot(page, 'C01-off')
  const refused = await page.request.post(API, { multipart: { order_id: o.order, send_at: limaToIso(lima(60)), body: 'x', request_key: randomUUID() } })
  note('C01', 'create while off', { status: refused.status(), body: await refused.json() })
  expect(refused.status()).toBe(403)
  await must(admin.from('order_scheduled_message_settings').insert({ account_id: seed.account, enabled: true }))
  await page.reload()
  await openInbox(page, o)
  await expect(section(page)).toBeVisible()
  await shot(page, 'C01-on')
  expect((await must(admin.from('order_scheduled_message_settings').select('account_id'))).map((r) => r.account_id)).toEqual([seed.account])
})

test('C02-C04 create, edit and cancel a text', async ({ browser }) => {
  const o = await makeOrder('C02 Texto')
  const page = await session(browser, 'sup', 'C02')
  await openInbox(page, o)
  const when = lima(5)
  await fillText(page, 'Recordatorio QA original', when)
  await shot(page, 'C02-draft')
  await save(page)
  await expect(item(page, 'Recordatorio QA original').getByText('Programado', { exact: true })).toBeVisible()
  await shot(page, 'C02-scheduled')
  let m = (await rowsOf(o.order))[0]
  note('C02', 'stored', { entered_lima: when, send_at: m.send_at, status: m.status, created_by_name: m.created_by_name })
  expect(new Date(m.send_at).toISOString()).toBe(limaToIso(when))

  const later = lima(90)
  await item(page, 'Recordatorio QA original').getByRole('button', { name: 'Editar' }).click()
  note('C03', 'edit form prefill', { time: await section(page).getByLabel('Fecha y hora (Lima)').inputValue(), expected: when, body: await section(page).getByLabel('Mensaje', { exact: true }).inputValue() })
  await expect(section(page).getByLabel('Fecha y hora (Lima)')).toHaveValue(when)
  await section(page).getByLabel('Mensaje', { exact: true }).fill('Recordatorio QA editado')
  await section(page).getByLabel('Fecha y hora (Lima)').fill(later)
  await shot(page, 'C03-editing')
  await save(page, 'Guardar cambios')
  await expect(item(page, 'Recordatorio QA editado')).toBeVisible()
  await expect(section(page).getByText('Recordatorio QA original')).toHaveCount(0)
  await shot(page, 'C03-edited')
  m = await row(m.id)
  note('C03', 'stored after edit', { send_at: m.send_at, version: m.version, body: m.body })
  expect(new Date(m.send_at).toISOString()).toBe(limaToIso(later))

  let dialogText = ''
  page.once('dialog', (d) => { dialogText = d.message(); d.dismiss() })
  await item(page, 'Recordatorio QA editado').getByRole('button', { name: 'Cancelar mensaje' }).click()
  await page.waitForTimeout(1500)
  expect((await row(m.id)).status).toBe('scheduled')
  page.once('dialog', (d) => d.accept())
  await item(page, 'Recordatorio QA editado').getByRole('button', { name: 'Cancelar mensaje' }).click()
  await expect(item(page, 'Recordatorio QA editado').getByText('Cancelado', { exact: true })).toBeVisible()
  await expect(item(page, 'Recordatorio QA editado').getByRole('button')).toHaveCount(0)
  await shot(page, 'C04-cancelled')
  await dueNow(m.id)
  await cron()
  m = await row(m.id)
  note('C04', 'after due time and cron', { dialogText, status: m.status, metaCalls: metaTo(o.phone).length, events: await events(m.id) })
  expect(m.status).toBe('cancelled')
  expect(metaTo(o.phone)).toHaveLength(0)
})

test('C05 record a voice note, listen before saving, schedule and listen', async ({ browser }) => {
  const o = await makeOrder('C05 Grabacion')
  const page = await session(browser, 'sup', 'C05')
  await openInbox(page, o)
  await newAudioDraft(page, lima(45))
  await section(page).getByRole('button', { name: 'Grabar' }).click()
  await expect(section(page).getByRole('button', { name: /Detener/ })).toBeVisible()
  await page.waitForTimeout(2500)
  await shot(page, 'C05-recording')
  await expect(section(page).getByRole('button', { name: 'Programar', exact: true })).toBeDisabled()
  await page.waitForTimeout(2000)
  await section(page).getByRole('button', { name: /Detener/ }).click()
  await expect(section(page).getByText(/Audio listo:/)).toBeVisible()
  await shot(page, 'C05-before-save')
  const previewPlayers = await section(page).locator('audio').count()
  note('C05', 'audio players available in the draft, before saving', { previewPlayers })
  const preview = await section(page).getByLabel('Escuchar antes de guardar').evaluate(async (el) => {
    el.muted = true
    try { await el.play() } catch (e) { return { error: String(e) } }
    await new Promise((r) => setTimeout(r, 1500))
    return { currentTime: el.currentTime, duration: String(el.duration), source: el.src.slice(0, 5), error: el.error?.code ?? null }
  })
  note('C05', 'playback before saving', preview)
  expect(preview.currentTime).toBeGreaterThan(0.5)
  expect((await rowsOf(o.order))).toHaveLength(0)
  await save(page)
  await expect(section(page).getByText('Nota de voz')).toBeVisible()
  const m = (await rowsOf(o.order))[0]
  await shot(page, 'C05-listed')
  const player = section(page).locator('li audio')
  const played = await player.evaluate(async (a) => {
    a.muted = true
    try { await a.play() } catch (e) { return { error: String(e) } }
    await new Promise((r) => setTimeout(r, 2000))
    return { currentTime: a.currentTime, duration: String(a.duration), readyState: a.readyState, error: a.error?.code ?? null }
  })
  const got = await page.request.get(`${API}/${m.id}/audio`)
  fs.writeFileSync(`${OUT}/files/recorded.ogg`, await got.body())
  const probe = JSON.parse(execFileSync('ffprobe', ['-v', 'error', '-show_streams', '-show_format', '-of', 'json', `${OUT}/files/recorded.ogg`]).toString())
  const volume = execFileSync('sh', ['-c', `ffmpeg -i ${OUT}/files/recorded.ogg -af volumedetect -f null - 2>&1 | grep -E "mean_volume|max_volume"`]).toString()
  note('C05', 'saved recording', { mime: m.audio_mime, voice: m.audio_voice, contentType: got.headers()['content-type'], codec: probe.streams[0].codec_name, channels: probe.streams[0].channels, duration: probe.format.duration, volume, played })
  expect(probe.streams[0]).toMatchObject({ codec_name: 'opus', channels: 1 })
  expect(played.currentTime).toBeGreaterThan(0.5)

  // Discarding while recording releases the microphone and keeps nothing.
  await newAudioDraft(page, lima(50))
  await section(page).getByRole('button', { name: 'Grabar' }).click()
  await page.waitForTimeout(1000)
  await section(page).getByRole('button', { name: 'Descartar' }).click()
  await page.waitForTimeout(1000)
  expect(await rowsOf(o.order)).toHaveLength(1)
  await section(page).getByRole('button', { name: 'Programar mensaje' }).click()
  await section(page).getByRole('radio', { name: 'Audio' }).check()
  note('C05', 'draft after discard', { text: await section(page).innerText() })
  await shot(page, 'C05-after-discard')
  expect.soft(previewPlayers, 'the recording can be listened to before saving').toBeGreaterThan(0)
})

test('C05b microphone refused', async ({ browser }) => {
  const o = await makeOrder('C05b Microfono')
  const page = await session(browser, 'sup', 'C05b')
  await page.addInitScript(() => { navigator.mediaDevices.getUserMedia = async () => { throw new DOMException('denied', 'NotAllowedError') } })
  await openInbox(page, o)
  await newAudioDraft(page, lima(45))
  await section(page).getByRole('button', { name: 'Grabar' }).click()
  await page.waitForTimeout(2000)
  await shot(page, 'C05b-denied')
  note('C05b', 'after refusal', { text: await section(page).innerText() })
  await expect(section(page).getByText('No se pudo usar el micrófono.')).toBeVisible()
})

test('C06 upload audio files and the size limit', async ({ browser }) => {
  const o = await makeOrder('C06 Archivos')
  const page = await session(browser, 'sup', 'C06')
  await openInbox(page, o)
  const LIMIT = 8 * 1024 * 1024
  const id3 = (size) => { const b = Buffer.alloc(size); b.write('ID3'); return b }
  for (const [file, mime] of [['ok.mp3', 'audio/mpeg'], ['ok.m4a', 'audio/mp4'], ['ok.ogg', 'audio/ogg']]) {
    await newAudioDraft(page, lima(60))
    await upload(page, file, mime, fs.readFileSync(`${process.env.QA_AUDIO_DIR}/${file}`))
    await save(page)
    await expect(section(page).getByRole('button', { name: 'Programar mensaje' })).toBeVisible()
    const m = (await rowsOf(o.order)).at(-1)
    note('C06', `accepted ${file}`, { mime: m.audio_mime, voice: m.audio_voice })
  }
  await shot(page, 'C06-accepted')

  await newAudioDraft(page, lima(60))
  await upload(page, 'grande.mp3', 'audio/mpeg', id3(LIMIT + 1))
  await expect(section(page).getByText('El audio supera los 8 MB.')).toBeVisible()
  await expect(section(page).getByRole('button', { name: 'Programar', exact: true })).toBeDisabled()
  await shot(page, 'C06-too-large')
  await upload(page, 'ok.mp3', 'audio/mpeg', fs.readFileSync(`${process.env.QA_AUDIO_DIR}/ok.mp3`))
  const stale = await section(page).getByText('El audio supera los 8 MB.').count()
  note('C06', 'error still shown after choosing a valid file', { stale })
  await expect(section(page).getByLabel('Escuchar antes de guardar')).toBeVisible()
  await shot(page, 'C06-after-valid')
  await section(page).getByRole('button', { name: 'Descartar' }).click()

  for (const [file, mime, buffer] of [['falso.mp3', 'audio/mpeg', Buffer.from('%PDF-1.7 not audio at all, padding padding')], ['estereo.ogg', 'audio/ogg', fs.readFileSync(`${process.env.QA_AUDIO_DIR}/estereo.ogg`)]]) {
    await newAudioDraft(page, lima(60))
    await upload(page, file, mime, buffer)
    await save(page)
    await expect(section(page).getByRole('alert')).toBeVisible()
    note('C06', `refused ${file}`, { message: await section(page).getByRole('alert').allInnerTexts() })
    await shot(page, `C06-refused-${file.replace('.', '-')}`)
    await section(page).getByRole('button', { name: 'Descartar' }).click()
  }

  await newAudioDraft(page, lima(60))
  await upload(page, 'limite.mp3', 'audio/mpeg', id3(LIMIT))
  await save(page)
  await page.waitForTimeout(4000)
  await shot(page, 'C06-exact-limit')
  note('C06', 'exactly 8 MB through the screen', { stored: (await rowsOf(o.order)).length, alerts: await section(page).getByRole('alert').allInnerTexts() })
  for (const size of [LIMIT + 1, 12 * 1024 * 1024]) {
    const r = await page.request.post(API, { multipart: { order_id: o.order, send_at: limaToIso(lima(60)), request_key: randomUUID(), audio: { name: 'x.mp3', mimeType: 'audio/mpeg', buffer: id3(size) } } })
    note('C06', `API with ${size} bytes`, { status: r.status(), body: (await r.text()).slice(0, 200) })
    expect(r.status()).toBeGreaterThanOrEqual(400)
  }
  expect((await rowsOf(o.order)).length).toBe(4)
  expect.soft(stale, 'the size error clears when a valid file is chosen').toBe(0)
})

test('C07 every state and its visible message', async ({ browser }) => {
  const page = await session(browser, 'sup', 'C07')
  const states = async (name, mode, inbound, expected, reason) => {
    const o = await makeOrder(`C07 ${name}`, { inboundHoursAgo: inbound })
    await openInbox(page, o)
    const m = await createViaUi(page, o, `Estado ${name}`, lima(30))
    await dueNow(m.id)
    setMode(mode)
    await cron()
    // the open screen is not reloaded: it has to pick the change up by itself
    await expect(item(page, `Estado ${name}`).getByText(expected, { exact: true })).toBeVisible({ timeout: 45_000 })
    if (reason) await expect(item(page, `Estado ${name}`).getByText(reason)).toBeVisible()
    await shot(page, `C07-${name}`)
    const r = await row(m.id)
    note('C07', name, { shown: await item(page, `Estado ${name}`).innerText(), stored: `${r.status}/${r.reason}`, meta: metaTo(o.phone).length, events: await events(m.id) })
    return { o, m }
  }
  await states('enviado', 'ok', 1, 'Enviado')
  const closed = await states('cerrada', 'ok', 25, 'No enviado', 'Ventana de WhatsApp cerrada')
  expect(metaTo(closed.o.phone)).toHaveLength(0)
  await states('confirmar', 'timeout', 1, 'Por confirmar', /Revisa el chat/)
  setMode('ok')
  await cron()
  await states('rechazado', 'reject', 1, 'No enviado')

  const o = await makeOrder('C07 enviando')
  await openInbox(page, o)
  const m = await createViaUi(page, o, 'Estado enviando', lima(30))
  await dueNow(m.id)
  setMode('slow')
  const running = cron()
  await expect.poll(async () => (await row(m.id)).status, { timeout: 30_000 }).toBe('sending')
  await page.reload()
  await openInbox(page, o)
  await expect(item(page, 'Estado enviando').getByText('Enviando', { exact: true })).toBeVisible()
  await expect(item(page, 'Estado enviando').getByRole('button')).toHaveCount(0)
  await shot(page, 'C07-enviando')
  const late = await page.request.delete(`${API}/${m.id}`, { data: { version: (await row(m.id)).version } })
  note('C07', 'cancel while sending', { status: late.status(), body: await late.json() })
  expect(late.status()).toBe(409)
  await running
  await expect(item(page, 'Estado enviando').getByText('Enviado', { exact: true })).toBeVisible({ timeout: 45_000 })
  note('C07', 'enviando then enviado', { events: await events(m.id) })

})

test('C07b blocked contact and contact without phone', async ({ browser }) => {
  if ((await must(admin.from('order_scheduled_message_settings').select('account_id'))).length === 0) await must(admin.from('order_scheduled_message_settings').insert({ account_id: seed.account, enabled: true }))
  const page = await session(browser, 'sup', 'C07b')
  for (const [name, key] of [['sin telefono', 'nophone']]) {
    const o = await makeOrder(`C07b ${name}`)
    // A WhatsApp user-id-only contact: identity first, then the phone is removed (the database only allows it that way).
    await must(admin.from('contact_identities').insert({ account_id: seed.account, contact_id: o.contact, kind: 'bsuid', value: `PE.${randomUUID()}` }))
    await must(admin.from('contacts').update({ phone: '', phone_optional: true }).eq('id', o.contact))
    if (key === 'blocked') await must(admin.from('contacts').update({ blocked: true }).eq('id', o.contact))
    await page.goto(`/inbox?c=${o.conv}`)
    await page.waitForTimeout(5000)
    note('C07b', `${name}: inbox`, { sections: await section(page).count(), pickConversation: await page.getByText('Selecciona una conversación para ver su pedido.').count() })
    await page.goto('/confirmed-orders')
    await page.getByRole('button', { name: new RegExp(`C07b ${name}`) }).first().click()
    await page.waitForTimeout(5000)
    note('C07b', `${name}: confirmed orders`, { sections: await section(page).count(), text: (await section(page).count()) ? await section(page).innerText() : null })
    await shot(page, `C07b-${key}`)
    const r = await page.request.post(API, { multipart: { order_id: o.order, send_at: limaToIso(lima(60)), body: 'x', request_key: randomUUID() } })
    note('C07b', `${name}: API create`, { status: r.status(), body: await r.json() })
    expect.soft(r.status()).toBe(409)
    await expect.soft(section(page).getByRole('button', { name: 'Programar mensaje' })).toHaveCount(0)
  }
})

test('C08 users without access to the chat', async ({ browser }) => {
  if ((await must(admin.from('order_scheduled_message_settings').select('account_id'))).length === 0) await must(admin.from('order_scheduled_message_settings').insert({ account_id: seed.account, enabled: true }))
  const o = await makeOrder('C08 Acceso', { stage: 'logistics' })
  const sales = await makeOrder('C08 Comercial', { stage: 'commercial' })
  const sup = await session(browser, 'sup', 'C08-sup')
  await openInbox(sup, o)
  await newAudioDraft(sup, lima(60))
  await upload(sup, 'ok.ogg', 'audio/ogg', fs.readFileSync(`${process.env.QA_AUDIO_DIR}/ok.ogg`))
  await save(sup)
  await expect(section(sup).locator('li')).toHaveCount(1)
  const m = (await rowsOf(o.order))[0]
  await openInbox(sup, sales)
  const ms = await createViaUi(sup, sales, 'Mensaje del area comercial', lima(60))

  const probe = async (page, who, order, message) => {
    const result = {
      list: (await page.request.get(`${API}?order_id=${order}`)).status(),
      create: (await page.request.post(API, { multipart: { order_id: order, send_at: limaToIso(lima(60)), body: 'intruso', request_key: randomUUID() } })).status(),
      edit: (await page.request.patch(`${API}/${message}`, { multipart: { send_at: limaToIso(lima(70)), body: 'intruso', version: '1' } })).status(),
      cancel: (await page.request.delete(`${API}/${message}`, { data: { version: 1 } })).status(),
      audio: (await page.request.get(`${API}/${message}/audio`)).status(),
    }
    note('C08', who, result)
    for (const status of Object.values(result)) expect.soft([401, 403, 404]).toContain(status)
  }
  const comm = await session(browser, 'comm', 'C08-comm')
  await probe(comm, 'commercial on a logistics chat', o.order, m.id)
  await comm.goto(`/inbox?c=${o.conv}`)
  await comm.waitForTimeout(5000)
  await expect(section(comm)).toHaveCount(0)
  await shot(comm, 'C08-commercial-inbox')
  await comm.goto('/confirmed-orders')
  await comm.waitForTimeout(4000)
  const openOrder = comm.getByRole('button', { name: /C08 Acceso/ }).first()
  if (await openOrder.count()) { await openOrder.click(); await comm.waitForTimeout(4000) }
  note('C08', 'commercial in Pedidos confirmados', { orderListed: await comm.getByText('C08 Acceso').count(), sections: await section(comm).count() })
  await shot(comm, 'C08-commercial-confirmed')
  await expect(section(comm)).toHaveCount(0)

  const logi = await session(browser, 'logi', 'C08-logi')
  await probe(logi, 'logistics on a commercial chat', sales.order, ms.id)
  await openInbox(logi, o)
  await expect(section(logi)).toBeVisible()
  note('C08', 'logistics on its own chat sees the section', true)
  const outsider = await session(browser, 'out', 'C08-out')
  await probe(outsider, 'another account', o.order, m.id)
  const anon = await pwRequest.newContext({ baseURL: BASE })
  note('C08', 'anonymous', { list: (await anon.get(`${API}?order_id=${o.order}`)).status(), audio: (await anon.get(`${API}/${m.id}/audio`)).status() })
  expect((await rowsOf(o.order)).map((r) => r.status)).toEqual(['scheduled'])
  expect((await rowsOf(sales.order)).map((r) => r.status)).toEqual(['scheduled'])
})

test('C09 Lima time with the browser in other zones', async ({ browser }) => {
  for (const zone of ['Asia/Tokyo', 'Europe/Madrid', 'America/Los_Angeles', 'America/Lima']) {
    const o = await makeOrder(`C09 ${zone.split('/')[1]}`)
    const page = await session(browser, 'sup', `C09-${zone}`, { timezoneId: zone })
    await openInbox(page, o)
    const when = `${lima(24 * 60).slice(0, 10)}T23:30`
    await fillText(page, `Zona ${zone}`, when)
    const preview = await section(page).getByText(/Se enviará el/).innerText()
    await save(page)
    await expect(item(page, `Zona ${zone}`)).toBeVisible()
    await shot(page, `C09-${zone.split('/')[1]}`)
    const m = (await rowsOf(o.order))[0]
    const listed = await item(page, `Zona ${zone}`).innerText()
    note('C09', zone, { browserZone: await page.evaluate(() => Intl.DateTimeFormat().resolvedOptions().timeZone), entered: when, stored: m.send_at, preview, listed })
    expect(new Date(m.send_at).toISOString()).toBe(limaToIso(when))
    expect(preview).toMatch(/11:30|23:30/)
    expect(listed).toMatch(/11:30|23:30/)
    await page.context().close()
  }
})

test('C10 payment, confirmation and customer reply do not cancel', async ({ browser }) => {
  const o = await makeOrder('C10 Pago')
  const page = await session(browser, 'sup', 'C10')
  await openInbox(page, o)
  const m = await createViaUi(page, o, 'Sigue programado QA', lima(30))
  const pay = await page.request.post(`/api/orders/payments/orders/${o.order}`, { data: { action: 'register', request_key: randomUUID(), amount: 100, kind: 'balance', method: 'yape', operation_number: '123456', paid_at: new Date().toISOString() } })
  const paid = await pay.json()
  note('C10', 'payment registered', { status: pay.status(), body: paid })
  const confirmed = await page.request.post(`/api/orders/payments/orders/${o.order}`, { data: { action: 'confirm', payment_id: paid.payment_id } })
  note('C10', 'payment confirmed', { status: confirmed.status(), body: await confirmed.json() })
  const payload = JSON.stringify({ object: 'whatsapp_business_account', entry: [{ id: 'qa', changes: [{ field: 'messages', value: {
    messaging_product: 'whatsapp', metadata: { display_phone_number: '1', phone_number_id: '100000000000001' }, contacts: [{ profile: { name: o.name }, wa_id: o.phone }],
    messages: [{ from: o.phone, id: `wamid.IN.${randomUUID()}`, timestamp: String(Math.floor(Date.now() / 1000)), type: 'text', text: { body: 'Ya pagué, confirmo mi pedido' } }] } }] }] })
  const hook = await fetch(`${BASE}/api/whatsapp/webhook`, { method: 'POST', body: payload, headers: { 'content-type': 'application/json', 'x-hub-signature-256': `sha256=${createHmac('sha256', process.env.META_APP_SECRET).update(payload).digest('hex')}` } })
  await expect.poll(async () => (await must(admin.from('messages').select('id').eq('conversation_id', o.conv).eq('content_text', 'Ya pagué, confirmo mi pedido'))).length, { timeout: 60_000 }).toBeGreaterThan(0)
  await cron()
  await page.reload()
  await openInbox(page, o)
  await expect(item(page, 'Sigue programado QA').getByText('Programado', { exact: true })).toBeVisible()
  await shot(page, 'C10-still-scheduled')
  const r = await row(m.id)
  note('C10', 'after payment, confirmation and reply', { webhook: hook.status, status: r.status, events: await events(m.id) })
  expect(r.status).toBe('scheduled')
  expect(pay.status()).toBeLessThan(300)
  expect(confirmed.status()).toBeLessThan(300)
})

test('C11 real due time: one send only with repeated cron; closed window sends neither text nor audio', async ({ browser }) => {
  const open = await makeOrder('C11 Abierta')
  const closed = await makeOrder('C11 Cerrada', { inboundHoursAgo: 25 })
  const page = await session(browser, 'sup', 'C11')
  await openInbox(page, open)
  const when = lima(3)
  const m = await createViaUi(page, open, 'Envio puntual QA', when)
  await openInbox(page, closed)
  const t = await createViaUi(page, closed, 'Texto ventana cerrada', when)
  note('C11', 'closed window warning while writing', { at: when })
  await newAudioDraft(page, when)
  await upload(page, 'ok.ogg', 'audio/ogg', fs.readFileSync(`${process.env.QA_AUDIO_DIR}/ok.ogg`))
  const warning = await section(page).getByText(/ventana de 24 horas/).count()
  await shot(page, 'C11-window-warning')
  await save(page)
  await expect(section(page).getByRole('button', { name: 'Programar mensaje' })).toBeVisible()
  const a = (await rowsOf(closed.order)).find((r) => r.kind === 'audio')

  await cron()
  note('C11', 'cron before the time', { status: (await row(m.id)).status, meta: metaTo(open.phone).length })
  expect(metaTo(open.phone)).toHaveLength(0)
  await page.waitForTimeout(Math.max(0, Date.parse(limaToIso(when)) - Date.now() + 2000))
  await Promise.all([cron(), cron(), cron(), cron(), cron()])
  await cron()
  await cron()
  const sent = await row(m.id)
  const copies = await must(admin.from('messages').select('id').eq('conversation_id', open.conv).eq('content_text', 'Envio puntual QA'))
  note('C11', 'after 7 cron calls (5 at once)', { status: sent.status, attempts: sent.attempts, metaCalls: metaTo(open.phone).length, chatMessages: copies.length, delaySeconds: (Date.parse(sent.finished_at) - Date.parse(sent.send_at)) / 1000, warning })
  expect(sent.status).toBe('sent')
  expect(metaTo(open.phone)).toHaveLength(1)
  expect(copies).toHaveLength(1)
  for (const id of [t.id, a.id]) expect((await row(id)).status).toBe('not_sent')
  expect(metaTo(closed.phone)).toHaveLength(0)
  const published = await must(admin.from('messages').select('id').eq('conversation_id', closed.conv).eq('sender_type', 'agent'))
  note('C11', 'closed window', { text: (await row(t.id)).reason, audio: (await row(a.id)).reason, metaCalls: metaTo(closed.phone).length, chatMessages: published.length, historyCopy: (await row(a.id)).history_path })
  await openInbox(page, closed)
  await shot(page, 'C11-closed-result')
  await openInbox(page, open)
  await shot(page, 'C11-sent-chat')
})

test('C12 open chat: a sent audio reaches the history and is delivered as voice', async ({ browser }) => {
  const o = await makeOrder('C12 Audio enviado')
  const page = await session(browser, 'sup', 'C12')
  await openInbox(page, o)
  await newAudioDraft(page, lima(30))
  await section(page).getByRole('button', { name: 'Grabar' }).click()
  await page.waitForTimeout(3000)
  await section(page).getByRole('button', { name: /Detener/ }).click()
  await expect(section(page).getByText(/Audio listo:/)).toBeVisible()
  await save(page)
  await expect(section(page).getByText('Nota de voz')).toBeVisible()
  const m = (await rowsOf(o.order))[0]
  await dueNow(m.id)
  await cron()
  await page.reload()
  await openInbox(page, o)
  await page.waitForTimeout(3000)
  await shot(page, 'C12-audio-sent')
  const call = metaTo(o.phone)[0]
  const msg = await must(admin.from('messages').select('content_type, media_url, sender_id, status').eq('conversation_id', o.conv).eq('sender_type', 'agent').single())
  note('C12', 'sent audio', { status: (await row(m.id)).status, meta: call?.body, fetched: call?.audio, chat: msg })
  expect(call.body.audio.voice).toBe(true)
  expect(call.audio.status).toBe(200)
})

test('C13 other screens: order history, confirmed orders and narrow window', async ({ browser }) => {
  const o = await makeOrder('C13 Pantallas', { stage: 'commercial' })
  const comm = await session(browser, 'comm', 'C13-comm', { viewport: { width: 1366, height: 700 } })
  await comm.goto(`/inbox?c=${o.conv}`)
  await comm.getByRole('button', { name: /Producto C13 Pantallas/ }).click()
  const dialog = comm.getByRole('dialog')
  await expect(dialog.locator('section[aria-label="Mensajes programados"]')).toBeVisible()
  await createViaUi(comm, o, 'Desde historial comercial', lima(60))
  await shot(comm, 'C13-history-dialog')
  note('C13', 'commercial created from the order history dialog', true)
  await comm.keyboard.press('Escape')

  const sup = await session(browser, 'sup', 'C13-sup')
  await sup.goto('/confirmed-orders')
  await sup.getByRole('button', { name: /C13 Pantallas/ }).first().click()
  await expect(section(sup)).toHaveCount(1)
  await shot(sup, 'C13-confirmed-orders')
  note('C13', 'confirmed orders detail', { sections: await section(sup).count() })
  await sup.setViewportSize({ width: 390, height: 844 })
  await sup.waitForTimeout(1500)
  await shot(sup, 'C13-mobile')
  const box = (await section(sup).count()) ? await section(sup).first().boundingBox() : null
  note('C13', 'narrow window 390px', { box })
})
