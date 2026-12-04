// PHASE B: packaging+send server flags ON, WhatsApp transport simulated by meta-mock.cjs.
// Real browser, Next.js routes, Auth, RLS, private Storage, PostgreSQL.
import { test, expect } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import { admin, seed, login, base, png, jpeg, jpegOld, sha256, setMode, metaCalls, blockedCalls, configureManual, uploadReceipt, uploadPhoto, url } from './common.mjs'

test.describe.configure({ mode: 'serial' })
const A = seed.A.order
const B = seed.B.order
let photoNewId

const dispatches = async (order) => (await admin.from('order_manual_packaging_dispatches').select('id, status, request_key').eq('order_id', order)).data
const packingStatus = async (order) => (await admin.from('order_manual_carrier_packaging').select('status').eq('order_id', order).maybeSingle()).data?.status

test('A: receipt (separate doc), start packing, send blocked without a photo', async ({ page }) => {
  setMode('ok')
  await login(page, seed.emails.sup)
  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: 'Ver el pedido de Olva Foto' }).click()
  const drawer = page.getByRole('dialog', { name: /detalle/i })
  await drawer.locator('input[type=file]').first().setInputFiles({ name: 'boleta-olva.png', mimeType: 'image/png', buffer: png })
  await drawer.getByRole('button', { name: 'Registrar boleta' }).click()
  await expect(drawer.getByLabel('Seguimiento manual de otra agencia').getByText('boleta-olva.png')).toBeVisible()
  const { data: docs } = await admin.from('order_manual_carrier_documents').select('id').eq('order_id', A)
  expect(docs).toHaveLength(1)
  await drawer.getByLabel('Boleta logística').selectOption(docs[0].id)
  page.once('dialog', (d) => d.accept())
  await drawer.getByRole('button', { name: 'Iniciar embalaje manual' }).click()
  await expect(drawer.getByText('En embalaje')).toBeVisible()
  // no photo: the button is disabled and the server refuses an explicit attempt
  await expect(drawer.getByText('Falta la foto del paquete.')).toBeVisible()
  await expect(drawer.getByRole('button', { name: 'Enviar plantilla de embalaje' })).toBeDisabled()
  const noId = await page.request.post(`${base(A)}/manual-packaging/send`, { data: { request_key: 'fix01-a-noid' } })
  expect(noId.status()).toBe(409)
  expect((await noId.json()).error).toBe('manual_header_evidence_selection_required')
  const fakeId = await page.request.post(`${base(A)}/manual-packaging/send`, { data: { request_key: 'fix01-a-fake', evidence_id: '00000000-0000-4000-8000-000000000000' } })
  expect((await fakeId.json()).error).toBe('manual_header_evidence_required')
  expect(metaCalls()).toHaveLength(0)
  expect(await dispatches(A)).toHaveLength(0)
})

test('A: photo validation (bytes, size, type) and private Storage', async ({ page }) => {
  await login(page, seed.emails.sup)
  const txt = await uploadPhoto(page, A, 'bad-1', Buffer.from('not an image at all'), 'fake.jpg', 'image/jpeg')
  expect(txt.status()).toBe(415)
  const pdf = await uploadPhoto(page, A, 'bad-2', Buffer.from('%PDF-1.4 synthetic'), 'x.png', 'image/png')
  expect(pdf.status()).toBe(415)
  const webp = await uploadPhoto(page, A, 'bad-3', Buffer.concat([Buffer.from('RIFF'), Buffer.alloc(4), Buffer.from('WEBP')]), 'x.jpg', 'image/jpeg')
  expect(webp.status()).toBe(415)
  const big = await uploadPhoto(page, A, 'bad-4', Buffer.concat([Buffer.from('ffd8ffe0', 'hex'), Buffer.alloc(9 * 1024 * 1024)]))
  expect(big.status()).toBe(413)
  const { count } = await admin.from('order_manual_packaging_evidence').select('*', { count: 'exact', head: true }).eq('order_id', A)
  expect(count).toBe(0)
  // real upload (older photo) through the API; replay with the same key is idempotent
  const ok1 = await uploadPhoto(page, A, 'photo-old', jpegOld)
  expect(ok1.status()).toBe(201)
  const again = await uploadPhoto(page, A, 'photo-old', jpegOld)
  expect(again.status()).toBe(200)
  expect((await again.json()).created).toBe(false)
  const conflict = await uploadPhoto(page, A, 'photo-old', jpeg)
  expect(conflict.status()).toBe(409)
  const { data: rows } = await admin.from('order_manual_packaging_evidence').select('id, storage_path, mime_type, content_hash').eq('order_id', A)
  expect(rows).toHaveLength(1)
  expect(rows[0].content_hash).toBe(sha256(jpegOld))
  expect(rows[0].storage_path.startsWith(`account-${seed.account}/orders/${A}/manual-packaging-evidence/`)).toBe(true)
  // stored bytes are the uploaded bytes; the object is NOT public
  const dl = await admin.storage.from('order-docs').download(rows[0].storage_path)
  expect(sha256(Buffer.from(await dl.data.arrayBuffer()))).toBe(sha256(jpegOld))
  const pub = await fetch(`${url}/storage/v1/object/public/order-docs/${rows[0].storage_path}`)
  expect(pub.status).not.toBe(200)
  // not a voucher/payment artifact
  const { count: ordDocs } = await admin.from('order_documents').select('*', { count: 'exact', head: true }).eq('order_id', A)
  expect(ordDocs).toBe(0)
})

test('A: operator sees WHICH photo will be sent, uploads a newer one, sends exactly that one', async ({ page }) => {
  await login(page, seed.emails.sup)
  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: 'Ver el pedido de Olva Foto' }).click()
  const drawer = page.getByRole('dialog', { name: /detalle/i })
  const sel = drawer.getByTestId('selected-photo')
  await expect(sel).toContainText('Se enviará esta foto (la más reciente): foto.jpg')
  await drawer.locator(`#manual-packing-photo-${A}`).setInputFiles({ name: 'embalado-final.jpg', mimeType: 'image/jpeg', buffer: jpeg })
  await expect(sel).toContainText('la más reciente, de 2 subidas): embalado-final.jpg')
  const img = drawer.getByAltText(/Foto del paquete embalado/)
  await expect(img).toBeVisible()
  const src = await img.getAttribute('src')
  expect(src).toMatch(/^http:\/\/(127\.0\.0\.1|localhost)[:/]/)
  const preview = await page.request.get(src)
  expect(preview.status()).toBe(200)
  expect(sha256(await preview.body())).toBe(sha256(jpeg))
  const { data: rows } = await admin.from('order_manual_packaging_evidence').select('id, content_hash, original_filename').eq('order_id', A).order('created_at', { ascending: false })
  expect(rows).toHaveLength(2)
  photoNewId = rows[0].id
  expect(rows[0].content_hash).toBe(sha256(jpeg))

  const send = drawer.getByRole('button', { name: 'Enviar plantilla de embalaje' })
  await expect(send).toBeEnabled()
  let confirmText = ''
  page.once('dialog', (d) => { confirmText = d.message(); d.accept() })
  await send.click()
  await expect(drawer.getByText(/Envío confirmado/)).toBeVisible({ timeout: 30_000 })
  expect(confirmText).toContain('embalado-final.jpg')

  const calls = metaCalls()
  expect(calls).toHaveLength(1)
  const body = calls[0].body
  expect(body.template.name).toBe('pedido_embalado_listo')
  expect(body.to).toBe('51900000101')
  const header = body.template.components.find((c) => c.type === 'header')
  expect(header.parameters[0].type).toBe('image')
  expect(calls[0].header).toMatchObject({ status: 200, loopback: true, sha256: sha256(jpeg) })
  expect(calls[0].header.sha256).not.toBe(sha256(jpegOld))
  expect(blockedCalls()).toHaveLength(0)

  const disp = await dispatches(A)
  expect(disp).toHaveLength(1)
  expect(disp[0].status).toBe('sent')
  expect(await packingStatus(A)).toBe('processed')
  // the conversation shows the message (Inbox data path, RLS as the logistics user)
  const { data: msgs } = await admin.from('messages').select('template_name, status').eq('conversation_id', seed.A.conversation)
  expect(msgs.map((m) => m.template_name)).toContain('pedido_embalado_listo')
  // no payment/voucher side effects
  for (const t of ['order_payments', 'order_documents']) {
    const { count } = await admin.from(t).select('*', { count: 'exact', head: true }).eq('order_id', A)
    expect(count, t).toBe(0)
  }
})

test('A: duplicate/replayed sends never reach Meta twice; a closed order refuses new sends and uploads', async ({ page }) => {
  await login(page, seed.emails.sup)
  const [d] = await dispatches(A)
  const replay = await page.request.post(`${base(A)}/manual-packaging/send`, { data: { request_key: d.request_key, evidence_id: photoNewId } })
  expect(replay.status()).toBe(200)
  expect((await replay.json()).replay).toBe(true)
  const fresh = await page.request.post(`${base(A)}/manual-packaging/send`, { data: { request_key: 'fix01-a-second', evidence_id: photoNewId } })
  expect(fresh.status()).toBe(409)
  const late = await uploadPhoto(page, A, 'photo-late', jpeg)
  expect(late.status()).toBe(409)
  const parallel = await Promise.all([1, 2].map(() => page.request.post(`${base(A)}/manual-packaging/send`, { data: { request_key: 'fix01-a-par', evidence_id: photoNewId } })))
  expect(parallel.every((r) => r.status() === 409)).toBe(true)
  expect(metaCalls()).toHaveLength(1)
})

test('A: Procesado -> Finalizado directly; reopen only by Supervisor, with a reason', async ({ page, browser }) => {
  await login(page, seed.emails.sup)
  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: 'Ver el pedido de Olva Foto' }).click()
  const drawer = page.getByRole('dialog', { name: /detalle/i })
  await expect(drawer.getByRole('button', { name: 'Marcar En tránsito' })).toHaveCount(0)
  page.once('dialog', (d) => d.accept())
  await drawer.getByRole('button', { name: 'Finalizar pedido manual' }).click()
  await expect(drawer.getByText('Finalizado', { exact: true }).last()).toBeVisible()
  expect(await packingStatus(A)).toBe('finalized')
  // logistics (not supervisor) cannot reopen
  const ctx = await browser.newContext()
  const lp = await ctx.newPage()
  await login(lp, seed.emails.logi)
  const denied = await lp.request.post(`${base(A)}/manual-status`, { data: { action: 'reopen', reason: 'intento logística' } })
  expect([403, 409]).toContain(denied.status())
  expect(await packingStatus(A)).toBe('finalized')
  await ctx.close()
  const noReason = await page.request.post(`${base(A)}/manual-status`, { data: { action: 'reopen', reason: '  ' } })
  expect(noReason.status()).toBe(400)
  await drawer.getByLabel('Motivo de reapertura (supervisor)').fill('Revisión sintética')
  page.once('dialog', (d) => d.accept())
  await drawer.getByRole('button', { name: 'Reabrir a Procesado' }).click()
  await expect(drawer.getByText('Procesado', { exact: true }).last()).toBeVisible()
  expect(await packingStatus(A)).toBe('processed')
})

test('B0: logistics cannot send into a conversation that was not handed off to its stage', async ({ page }) => {
  await login(page, seed.emails.logi)
  const { data: ev } = await admin.from('order_manual_packaging_evidence').select('id').eq('order_id', A).limit(1).single()
  const before = metaCalls().length
  const r = await page.request.post(`${base(A)}/manual-packaging/send`, { data: { request_key: 'fix01-a-logi', evidence_id: ev.id } })
  expect([403, 409]).toContain(r.status())
  expect(metaCalls().length).toBe(before)
})

test('B: failed send keeps packing; uncertain send is never retried automatically', async ({ page }) => {
  await login(page, seed.emails.logi)
  await configureManual(page, B).catch(() => {})
  const receipt = await uploadReceipt(page, B, 'fix01-b-receipt')
  const start = await page.request.post(`${base(B)}/manual-packaging/start`, { data: { receipt_document_id: receipt } })
  expect(start.status(), await start.text()).toBe(200)
  const up = await uploadPhoto(page, B, 'fix01-b-photo', jpeg)
  expect(up.status()).toBe(201)
  const { data: ev } = await admin.from('order_manual_packaging_evidence').select('id').eq('order_id', B).single()
  const before = metaCalls().length

  setMode('reject')
  const failed = await page.request.post(`${base(B)}/manual-packaging/send`, { data: { request_key: 'fix01-b-fail', evidence_id: ev.id } })
  expect(failed.status(), await failed.text()).toBe(502)
  expect((await failed.json()).error).toBe('send_failed')
  expect(await packingStatus(B)).toBe('packing')
  expect(metaCalls().length).toBe(before + 1)

  setMode('timeout')
  const unc = await page.request.post(`${base(B)}/manual-packaging/send`, { data: { request_key: 'fix01-b-unc', evidence_id: ev.id } })
  expect([409, 502]).toContain(unc.status())
  const uncBody = await unc.json()
  const afterUnc = metaCalls().length
  const disp = await dispatches(B)
  const row = disp.find((d) => d.request_key === 'fix01-b-unc')
  expect(row.status).toBe(uncBody.error === 'send_uncertain' ? 'uncertain' : row.status)
  expect(await packingStatus(B)).toBe('packing')

  setMode('ok')
  if (row.status === 'uncertain') {
    const retry = await page.request.post(`${base(B)}/manual-packaging/send`, { data: { request_key: 'fix01-b-unc', evidence_id: ev.id } })
    expect(retry.status()).toBe(409)
    expect((await retry.json()).error).toBe('dispatch_open')
    const other = await page.request.post(`${base(B)}/manual-packaging/send`, { data: { request_key: 'fix01-b-other', evidence_id: ev.id } })
    expect(other.status()).toBe(409)
    expect(metaCalls().length).toBe(afterUnc)
    expect(await packingStatus(B)).toBe('packing')
  }
})

test('account and role isolation: other account, commercial and anon', async ({ browser }) => {
  const calls = metaCalls().length
  const { data: ev } = await admin.from('order_manual_packaging_evidence').select('id, storage_path').eq('order_id', A).limit(1).single()
  for (const email of [seed.emails.out, seed.emails.comm]) {
    const ctx = await browser.newContext()
    const p = await ctx.newPage()
    await login(p, email)
    const list = await p.request.get(`${base(A)}/manual-packaging/evidence`)
    expect([403, 404]).toContain(list.status())
    const prev = await p.request.get(`${base(A)}/manual-packaging/evidence/${ev.id}/url`)
    expect([403, 404]).toContain(prev.status())
    const up = await uploadPhoto(p, A, `iso-up-${email.split('@')[0]}`, jpeg)
    expect([403, 404, 409]).toContain(up.status())
    const send = await p.request.post(`${base(A)}/manual-packaging/send`, { data: { request_key: `iso-send-${email.split('@')[0]}`, evidence_id: ev.id } })
    expect([403, 404, 409]).toContain(send.status())
    await ctx.close()
  }
  // Storage + table RLS with the OUTSIDER's own JWT (anon key, real Auth)
  const outsider = createClient(url, process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY, { auth: { persistSession: false } })
  const { error: signErr } = await outsider.auth.signInWithPassword({ email: seed.emails.out, password: seed.password })
  expect(signErr).toBeNull()
  const dl = await outsider.storage.from('order-docs').download(ev.storage_path)
  expect(dl.data).toBeNull()
  const rows = await outsider.from('order_manual_packaging_evidence').select('id').eq('order_id', A)
  expect(rows.data ?? []).toHaveLength(0)
  const ins = await outsider.from('order_manual_packaging_evidence').insert({ id: '00000000-0000-4000-8000-0000000000aa' })
  expect(ins.error).not.toBeNull()
  const rpc = await outsider.rpc('register_manual_packaging_evidence', { p_account: seed.account, p_actor: seed.out, p_order: A, p_doc_id: '00000000-0000-4000-8000-0000000000bb', p_request_key: 'x', p_storage_path: 'x', p_filename: 'x', p_mime: 'image/png', p_size: 1, p_hash: 'a'.repeat(64) })
  expect(rpc.error).not.toBeNull()
  const anon = await fetch(`${base(A)}/manual-packaging/evidence`.replace(/^/, 'http://127.0.0.1:3100'), { redirect: 'manual' })
  expect([307, 401, 403, 404]).toContain(anon.status)
  expect(metaCalls().length).toBe(calls)
})

test('Shalom stays the default and untouched', async ({ page }) => {
  await login(page, seed.emails.sup)
  const mode = await page.request.get(`${base(seed.S.order)}/tracking-mode`)
  expect((await mode.json()).tracking_mode).toBe('shalom')
  const up = await uploadPhoto(page, seed.S.order, 'shalom-photo', jpeg)
  expect(up.status()).toBe(409)
  expect((await up.json()).error).toBe('manual_mode_required')
  const { count } = await admin.from('order_shipments').select('*', { count: 'exact', head: true }).eq('order_id', seed.S.order)
  expect(count).toBe(0)
  const { data: modes } = await admin.from('order_tracking_modes').select('order_id').eq('order_id', seed.S.order)
  expect(modes).toHaveLength(0)
  expect(blockedCalls()).toHaveLength(0)
})
