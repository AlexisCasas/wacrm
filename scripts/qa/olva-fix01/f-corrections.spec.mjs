// OLVA-FIX-02 corrections. PHASE F: correction flags ON (+ send, resolution, packaging); PHASE G: correction server flags OFF.
// Real browser, Next routes, Auth, RLS, private Storage, PostgreSQL. WhatsApp simulated by meta-mock.cjs. Synthetic data only.
import { test, expect } from '@playwright/test'
import { admin, seed, login, base, png, jpeg, jpegOld, sha256, setMode, metaCalls, blockedCalls, configureManual, uploadReceipt, uploadPhoto } from './common.mjs'

test.describe.configure({ mode: 'serial' })
const phase = process.env.FIX01_PHASE
const LIMIT = { withdraw: 10, restart: 10, rsend: 10, psend: 10 }
const stamps = new Map()
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
// Stay below the per-user rate limits of the routes so a legitimate QA run never sees a 429.
async function budget(who, bucket, n = 1) {
  const k = `${who}:${bucket}`
  for (;;) {
    const now = Date.now()
    const live = (stamps.get(k) ?? []).filter((t) => now - t < 61_000)
    if (live.length + n <= LIMIT[bucket] - 1) { stamps.set(k, [...live, ...Array(n).fill(now)]); return }
    await sleep(Math.max(1000, 61_000 - (now - live[0])))
  }
}
let U
let phoneSeq = phase === 'N' ? 51900003000 : phase === 'G' ? 51900002000 : 51900001000
async function newOrder(name) {
  phoneSeq += 1
  const c = await admin.from('contacts').insert({ account_id: seed.account, user_id: seed.sup, phone: String(phoneSeq), name }).select('id').single()
  const cv = await admin.from('conversations').insert({ account_id: seed.account, user_id: seed.sup, contact_id: c.data.id }).select('id').single()
  const o = await admin.from('order_confirmations').insert({
    account_id: seed.account, conversation_id: cv.data.id, customer_name: name, phone: String(phoneSeq), product: 'Producto sintético',
    quantity: 1, price: 99, destination: 'Lima', seller_name: 'QA', confirmed_by_name: 'QA', request_key: `f2-${phase}-${name.replace(/[^A-Za-z0-9]/g, '-')}`, delivery_status: 'held',
  }).select('id').single()
  if (o.error) throw new Error(JSON.stringify(o.error))
  return o.data.id
}
async function manualOrder(name, receipts = 1) {
  const o = await newOrder(name)
  await configureManual(U.sup, o, 'Olva QA')
  const docs = []
  for (let i = 0; i < receipts; i++) docs.push(await uploadReceipt(U.sup, o, `f2-${phase}-${name.replace(/[^A-Za-z0-9]/g, '-')}-${i}`))
  return { o, docs }
}
const post = async (page, path, data) => page.request.post(path, { data })
const withdraw = async (who, o, d, key, reason, ack) => {
  await budget(who, 'withdraw')
  return post(U[who], `${base(o)}/manual-carrier-documents/${d}/withdraw`, { request_key: key, reason, ...(ack ? { acknowledge_sent: true } : {}) })
}
const restart = async (who, o, key, reason) => {
  await budget(who, 'restart')
  return post(U[who], `${base(o)}/manual-packaging/restart`, { request_key: key, reason })
}
const pack = async (o) => (await admin.from('order_manual_carrier_packaging').select('status,receipt_document_id,started_at').eq('order_id', o).maybeSingle()).data
const withdrawals = async (o) => (await admin.from('order_manual_carrier_document_withdrawals').select('*').eq('order_id', o)).data
const restarts = async (o) => (await admin.from('order_manual_packaging_restarts').select('*').eq('order_id', o)).data
const rdisp = async (o) => (await admin.from('order_manual_carrier_receipt_dispatches').select('id,status,request_key,document_id').eq('order_id', o)).data
// Mejora 2: a "not sent" resolution waits 10 minutes (a late Meta answer); the test ages the attempt instead of waiting.
const ageDispatch = async (id, minutes = 20) => {
  const shift = (iso) => (iso ? new Date(new Date(iso).getTime() - minutes * 60_000).toISOString() : null)
  const { data: cur } = await admin.from('order_manual_carrier_receipt_dispatches').select('claimed_at,sending_at,finished_at').eq('id', id).single()
  const { error } = await admin.from('order_manual_carrier_receipt_dispatches')
    .update({ claimed_at: shift(cur.claimed_at), sending_at: shift(cur.sending_at), finished_at: shift(cur.finished_at) }).eq('id', id)
  expect(error).toBeNull()
}
const pdisp = async (o) => (await admin.from('order_manual_packaging_dispatches').select('id,status,request_key').eq('order_id', o)).data
const startPacking = async (o, doc) => { const r = await post(U.sup, `${base(o)}/manual-packaging/start`, { receipt_document_id: doc }); expect(r.status(), await r.text()).toBe(200) }
async function photo(o, key, buf = jpeg) { const r = await uploadPhoto(U.sup, o, key, buf); expect(r.status(), await r.text()).toBe(201); return (await r.json()).evidence.id }
async function sendTemplate(who, o, key, evidenceId) {
  await budget(who, 'psend')
  return post(U[who], `${base(o)}/manual-packaging/send`, { request_key: key, evidence_id: evidenceId })
}
async function sendReceipt(who, o, d, key) {
  await budget(who, 'rsend')
  return post(U[who], `${base(o)}/manual-carrier-documents/${d}/send`, { request_key: key })
}
async function openDrawer(page, name) {
  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: `Ver el pedido de ${name}` }).click()
  return page.getByRole('dialog', { name: /detalle/i })
}

test.beforeAll(async ({ browser }) => {
  U = {}
  for (const [who, email] of [['sup', seed.emails.sup], ['logi', seed.emails.logi], ['comm', seed.emails.comm], ['out', seed.emails.out]]) {
    const ctx = await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })
    U[who] = await ctx.newPage()
    await login(U[who], email)
  }
})

if (phase === 'F') {
  test('F1 (1) withdraw a receipt before it is sent: recorded, hidden, original kept', async () => {
    setMode('ok')
    const { o, docs } = await manualOrder('F1 Retiro', 2)
    const [d1, d2] = docs
    expect((await withdraw('logi', o, d1, 'f1-w', '')).status()).toBe(400)
    expect((await withdraw('logi', o, d1, 'f1-w', 'x'.repeat(501))).status()).toBe(400)
    expect(await withdrawals(o)).toHaveLength(0)
    const r = await withdraw('logi', o, d1, 'f1-w', 'Boleta de otro pedido')
    expect(r.status(), await r.text()).toBe(200)
    expect(await r.json()).toMatchObject({ status: 'withdrawn', changed: true, was_sent: false })
    const rows = await withdrawals(o)
    expect(rows).toHaveLength(1)
    expect(rows[0]).toMatchObject({ document_id: d1, actor_user_id: seed.logi, actor_role: 'logistics', reason: 'Boleta de otro pedido', was_sent: false })
    // original document and its private file are untouched
    const doc = (await admin.from('order_manual_carrier_documents').select('storage_path').eq('id', d1).single()).data
    const dl = await admin.storage.from('order-docs').download(doc.storage_path)
    expect(dl.error).toBeNull()
    expect(sha256(Buffer.from(await dl.data.arrayBuffer()))).toBe(sha256(png))
    // hidden from the active list, present in history
    const list = await (await U.logi.request.get(`${base(o)}/manual-carrier-documents`)).json()
    expect(list.documents.map((d) => d.id)).toEqual([d2])
    expect(list.withdrawn_documents.map((d) => d.id)).toEqual([d1])
    const hist = await (await U.logi.request.get(`${base(o)}/manual-corrections`)).json()
    expect(hist.receipt_withdrawals[0]).toMatchObject({ document_id: d1, reason: 'Boleta de otro pedido', actor_role: 'logistics' })
    // repeated operation: same key and a different key are both no-ops
    expect((await (await withdraw('logi', o, d1, 'f1-w', 'Boleta de otro pedido')).json()).changed).toBe(false)
    expect((await (await withdraw('sup', o, d1, 'f1-w-other', 'otra')).json()).changed).toBe(false)
    expect(await withdrawals(o)).toHaveLength(1)
    // the signed URL of the original is still readable for audit
    expect((await U.logi.request.get(`${base(o)}/manual-carrier-documents/${d1}/url`)).status()).toBe(200)
    expect(metaCalls()).toHaveLength(0)
  })

  test('F2 (2) a replacement can be uploaded and selected; the withdrawn one can be neither sent nor selected', async () => {
    const { o, docs: [d1] } = await manualOrder('F2 Reemplazo')
    expect((await withdraw('logi', o, d1, 'f2-w', 'Foto borrosa')).status()).toBe(200)
    const sendWithdrawn = await sendReceipt('sup', o, d1, 'f2-send')
    expect(sendWithdrawn.status()).toBe(409)
    expect((await sendWithdrawn.json()).error).toBe('document_withdrawn')
    expect(await rdisp(o)).toHaveLength(0)
    const selectOld = await post(U.sup, `${base(o)}/manual-packaging/start`, { receipt_document_id: d1 })
    expect(selectOld.status()).toBe(409)
    expect((await selectOld.json()).error).toBe('receipt_withdrawn')
    expect(await pack(o)).toBeNull()
    const fresh = await uploadReceipt(U.sup, o, 'f2-new')
    await startPacking(o, fresh)
    expect((await pack(o)).receipt_document_id).toBe(fresh)
    expect(metaCalls()).toHaveLength(0)
    expect(blockedCalls()).toHaveLength(0)
  })

  test('F3 (3) an uncertain receipt dispatch blocks the withdrawal until it is reconciled', async () => {
    const { o, docs: [d] } = await manualOrder('F3 Incierto')
    setMode('timeout')
    const before = metaCalls().length
    const s = await sendReceipt('sup', o, d, 'f3-send')
    expect(s.status()).toBe(409)
    expect(metaCalls().length).toBe(before + 1)
    setMode('ok')
    const rows = await rdisp(o)
    expect(rows).toHaveLength(1)
    expect(rows[0].status).toBe('uncertain')
    const blocked = await withdraw('logi', o, d, 'f3-w', 'Quiero retirarla')
    expect(blocked.status()).toBe(409)
    expect((await blocked.json()).error).toBe('dispatch_unreconciled')
    const asSup = await withdraw('sup', o, d, 'f3-w2', 'Quiero retirarla', true)
    expect((await asSup.json()).error).toBe('dispatch_unreconciled')
    expect(await withdrawals(o)).toHaveLength(0)
    expect(metaCalls().length).toBe(before + 1)
    // reconcile as NOT sent through the existing resolution endpoint, then the withdrawal works
    await ageDispatch(rows[0].id)
    const resolved = await post(U.sup, `${base(o)}/manual-carrier-documents/${d}/resolve`, { dispatch_id: rows[0].id, resolution: 'confirmed_not_sent', reason: 'Verificado en el panel de Meta', confirmed_checked: true })
    expect(resolved.status(), await resolved.text()).toBe(200)
    expect((await withdraw('logi', o, d, 'f3-w3', 'Ahora si')).status()).toBe(200)
    expect((await rdisp(o))[0].status).toBe('failed')
    expect(metaCalls().length).toBe(before + 1)
  })

  test('F3b Mejora 2: only a Supervisor reviews and resolves an uncertain send (routes, auth, evidence, double click)', async () => {
    const { o, docs: [d] } = await manualOrder('F3b Incierto')
    setMode('timeout')
    const before = metaCalls().length
    expect((await sendReceipt('sup', o, d, 'f3b-send')).status()).toBe(409)
    setMode('ok')
    const [row] = await rdisp(o)
    expect(row.status).toBe('uncertain')
    const url = `${base(o)}/manual-carrier-documents/${d}`
    expect((await U.logi.request.get(`${url}/resolution-review`)).status()).toBe(403)
    const review = await U.sup.request.get(`${url}/resolution-review`)
    expect(review.status(), await review.text()).toBe(200)
    expect((await review.json()).dispatches[0]).toMatchObject({ status: 'uncertain', can_resolve: true })
    const body = { dispatch_id: row.id, resolution: 'confirmed_not_sent', reason: 'Verificado en el panel de Meta', confirmed_checked: true }
    expect((await post(U.logi, `${url}/resolve`, body)).status()).toBe(403)
    expect((await post(U.sup, `${url}/resolve`, { ...body, confirmed_checked: undefined })).status()).toBe(400)
    expect((await post(U.sup, `${url}/resolve`, { ...body, reason: 'corto' })).status()).toBe(400)
    const early = await post(U.sup, `${url}/resolve`, body)
    expect(early.status()).toBe(409)
    expect((await early.json()).error).toBe('too_recent')
    expect((await rdisp(o))[0].status).toBe('uncertain')
    await ageDispatch(row.id)
    const results = await Promise.all([post(U.sup, `${url}/resolve`, body), post(U.sup, `${url}/resolve`, body), post(U.sup, `${url}/resolve`, body)])
    const bodies = await Promise.all(results.map((r) => r.json()))
    expect(results.map((r) => r.status())).toEqual([200, 200, 200])
    expect(bodies.filter((b) => b.changed === true)).toHaveLength(1)
    expect((await rdisp(o))[0].status).toBe('failed')
    // resolving never sends anything
    expect(metaCalls().length).toBe(before + 1)
  })

  test('F4 (4) a receipt already sent needs Supervisor review; the WhatsApp message is never unsent', async () => {
    const { o, docs: [d] } = await manualOrder('F4 Enviada')
    const sent = await sendReceipt('sup', o, d, 'f4-send')
    expect(sent.status(), await sent.text()).toBe(200)
    const calls = metaCalls().length
    const l = await withdraw('logi', o, d, 'f4-w1', 'Se envio la equivocada')
    expect(l.status()).toBe(409)
    expect((await l.json()).error).toBe('supervisor_review_required')
    const s1 = await withdraw('sup', o, d, 'f4-w2', 'Se envio la equivocada')
    expect((await s1.json()).error).toBe('sent_acknowledgement_required')
    expect(await withdrawals(o)).toHaveLength(0)
    const s2 = await withdraw('sup', o, d, 'f4-w3', 'Se envio la equivocada', true)
    expect(s2.status(), await s2.text()).toBe(200)
    expect(await s2.json()).toMatchObject({ changed: true, was_sent: true })
    expect((await withdrawals(o))[0]).toMatchObject({ actor_role: 'supervisor', was_sent: true, supervisor_reviewed: true })
    expect((await rdisp(o))[0].status).toBe('sent')
    expect(metaCalls().length).toBe(calls)
    // and it cannot be sent again
    const again = await sendReceipt('sup', o, d, 'f4-send-2')
    expect(again.status()).toBe(409)
    expect(metaCalls().length).toBe(calls)
  })

  test('F5 (5)(6) restart packaging with no template sent: photos kept as history and never reused', async () => {
    setMode('ok')
    const metaBase = metaCalls().length
    const { o, docs: [d1, d2] } = await manualOrder('F5 Reinicio', 2)
    await startPacking(o, d1)
    const oldPhoto = await photo(o, 'f5-photo-old', jpegOld)
    const before = await pack(o)
    expect((await restart('logi', o, 'f5-r', '')).status()).toBe(400)
    const r = await restart('logi', o, 'f5-r', 'Embale el paquete equivocado')
    expect(r.status(), await r.text()).toBe(200)
    expect(await r.json()).toMatchObject({ status: 'restarted', changed: true })
    expect((await pack(o)).status).toBe('restarted')
    const rs = await restarts(o)
    expect(rs).toHaveLength(1)
    expect(rs[0]).toMatchObject({ actor_user_id: seed.logi, actor_role: 'logistics', reason: 'Embale el paquete equivocado', prior_receipt_document_id: d1 })
    expect(rs[0].historical_evidence_ids).toEqual([oldPhoto])
    expect((await admin.from('order_manual_packaging_evidence').select('id').eq('id', oldPhoto)).data).toHaveLength(1)
    // payment side untouched; the order is "before packaging" for the UI
    expect((await admin.from('order_logistics').select('order_id').eq('order_id', o)).data).toHaveLength(0)
    const st = await (await U.logi.request.get(`${base(o)}/manual-status`)).json()
    expect(st).toMatchObject({ status: 'pending', restarted: true })
    // no photo can be uploaded or sent until a new cycle starts
    expect((await uploadPhoto(U.sup, o, 'f5-while-restarted', jpeg)).status()).toBe(409)
    // new cycle with a different receipt
    await startPacking(o, d2)
    const after = await pack(o)
    expect(after.receipt_document_id).toBe(d2)
    expect(Date.parse(after.started_at)).toBeGreaterThan(Date.parse(before.started_at))
    const ev = await (await U.sup.request.get(`${base(o)}/manual-packaging/evidence`)).json()
    expect(ev.evidence).toHaveLength(0)
    expect(ev.historical_evidence.map((e) => e.id)).toEqual([oldPhoto])
    const useOld = await sendTemplate('sup', o, 'f5-send-old', oldPhoto)
    expect(useOld.status()).toBe(409)
    expect((await useOld.json()).error).toBe('manual_header_evidence_required')
    expect(metaCalls().length).toBe(metaBase)
    expect(await pdisp(o)).toHaveLength(0)
    // a new photo is accepted and is exactly what Meta receives
    const newPhoto = await photo(o, 'f5-photo-new', jpeg)
    const ok = await sendTemplate('sup', o, 'f5-send-new', newPhoto)
    expect(ok.status(), await ok.text()).toBe(200)
    const calls = metaCalls().slice(metaBase)
    expect(calls).toHaveLength(1)
    expect(calls[0].header.sha256).toBe(sha256(jpeg))
    expect(calls[0].header.sha256).not.toBe(sha256(jpegOld))
    expect((await pack(o)).status).toBe('processed')
  })

  test('F6 (7) an uncertain or in-flight template dispatch blocks the restart until reconciled', async () => {
    const { o, docs: [d] } = await manualOrder('F6 Bloqueo')
    await startPacking(o, d)
    const ph = await photo(o, 'f6-photo')
    setMode('timeout')
    const before = metaCalls().length
    const s = await sendTemplate('sup', o, 'f6-send', ph)
    expect(s.status()).toBe(409)
    expect((await s.json()).error).toBe('send_uncertain')
    setMode('ok')
    expect(metaCalls().length).toBe(before + 1)
    const rows = await pdisp(o)
    expect(rows.map((x) => x.status)).toEqual(['uncertain'])
    for (const who of ['logi', 'sup']) {
      const r = await restart(who, o, `f6-r-${who}`, 'Quiero reiniciar', who === 'sup')
      expect(r.status()).toBe(409)
      expect((await r.json()).error).toBe('dispatch_unreconciled')
    }
    expect((await pack(o)).status).toBe('packing')
    expect(await restarts(o)).toHaveLength(0)
    expect(metaCalls().length).toBe(before + 1)
    const res = await admin.rpc('resolve_manual_packaging_dispatch', { p_account: seed.account, p_actor: seed.sup, p_dispatch: rows[0].id, p_resolution: 'confirmed_not_sent' })
    expect(res.error).toBeNull()
    expect((await restart('logi', o, 'f6-r-final', 'Conciliado: no salio')).status()).toBe(200)
    expect(metaCalls().length).toBe(before + 1)
  })

  test('F7 Procesado: a template already sent is never reverted; restart refused to Logistics and Supervisor', async () => {
    setMode('ok')
    const { o, docs: [d1] } = await manualOrder('F7 Procesado', 1)
    await startPacking(o, d1)
    const ph = await photo(o, 'f7-photo-1', jpegOld)
    expect((await sendTemplate('sup', o, 'f7-send-1', ph)).status()).toBe(200)
    expect((await pack(o)).status).toBe('processed')
    const calls = metaCalls().length
    for (const [who, key] of [['logi', 'f7-r1'], ['sup', 'f7-r2']]) {
      const r = await restart(who, o, key, 'Foto equivocada')
      expect(r.status()).toBe(409)
      expect((await r.json()).error).toBe('template_already_sent')
    }
    expect((await pack(o)).status).toBe('processed')
    expect(await restarts(o)).toHaveLength(0)
    expect(metaCalls().length).toBe(calls)
    expect((await pdisp(o)).map((x) => x.status)).toEqual(['sent'])
    // and the same send key still replays the original result, never a second WhatsApp message
    const replay = await sendTemplate('sup', o, 'f7-send-1', ph)
    expect(replay.status()).toBe(200)
    expect(metaCalls().length).toBe(calls)
  })

  test('F8 (8) permissions: Commercial, outsider, anonymous and cross-account are refused with no change', async () => {
    setMode('ok')
    const { o, docs: [d] } = await manualOrder('F8 Permisos')
    await startPacking(o, d)
    const spare = await uploadReceipt(U.sup, o, 'f8-spare')
    for (const who of ['comm', 'out']) {
      for (const [path, data] of [
        [`${base(o)}/manual-carrier-documents/${spare}/withdraw`, { request_key: `f8-${who}-w`, reason: 'x' }],
        [`${base(o)}/manual-packaging/restart`, { request_key: `f8-${who}-r`, reason: 'x' }],
      ]) {
        const r = await post(U[who], path, data)
        expect([403, 404], `${who} ${path} -> ${r.status()}`).toContain(r.status())
      }
      expect([403, 404]).toContain((await U[who].request.get(`${base(o)}/manual-corrections`)).status())
    }
    for (const path of [`${base(o)}/manual-carrier-documents/${spare}/withdraw`, `${base(o)}/manual-packaging/restart`]) {
      const anon = await fetch(`http://127.0.0.1:3100${path}`, { method: 'POST', redirect: 'manual', headers: { 'content-type': 'application/json' }, body: '{}' })
      expect([307, 401, 403, 404]).toContain(anon.status)
    }
    expect(await withdrawals(o)).toHaveLength(0)
    expect(await restarts(o)).toHaveLength(0)
    expect((await pack(o)).status).toBe('packing')
    // supervisor of ANOTHER account on this order
    const x = await post(U.out, `${base(o)}/manual-packaging/restart`, { request_key: 'f8-cross', reason: 'x' })
    expect([403, 404]).toContain(x.status())
    // Shalom control order: manual-only operations are refused and nothing changes
    const w = await withdraw('logi', seed.S.order, spare, 'f8-shalom-w', 'x')
    expect(w.status()).toBe(409)
    const r = await restart('logi', seed.S.order, 'f8-shalom-r', 'x')
    expect(r.status()).toBe(409)
    expect((await r.json()).error).toBe('manual_mode_required')
    expect(((await (await U.sup.request.get(`${base(seed.S.order)}/tracking-mode`)).json()).tracking_mode)).toBe('shalom')
    expect(await withdrawals(seed.S.order)).toHaveLength(0)
    // invalid input
    expect((await post(U.sup, `${base(o)}/manual-packaging/restart`, { request_key: 'bad key!', reason: 'x' })).status()).toBe(400)
    expect((await post(U.sup, `${base('not-a-uuid')}/manual-packaging/restart`, { request_key: 'k', reason: 'x' })).status()).toBe(400)
  })

  test('F9 (9) repeated and concurrent operations are idempotent and consistent', async () => {
    setMode('ok')
    const { o, docs: [d1, d2] } = await manualOrder('F9 Concurrencia', 2)
    // 5 parallel withdrawals of the same receipt with the same key -> one record
    await budget('logi', 'withdraw', 5)
    const same = await Promise.all(Array.from({ length: 5 }, () => post(U.logi, `${base(o)}/manual-carrier-documents/${d1}/withdraw`, { request_key: 'f9-w', reason: 'Carrera' })))
    const bodies = await Promise.all(same.map(async (r) => ({ s: r.status(), b: await r.json() })))
    expect(bodies.every((x) => x.s === 200), JSON.stringify(bodies)).toBe(true)
    expect(bodies.filter((x) => x.b.changed === true)).toHaveLength(1)
    expect(await withdrawals(o)).toHaveLength(1)
    // 4 parallel withdrawals with DIFFERENT keys for another receipt -> still one record
    await budget('logi', 'withdraw', 4)
    const diff = await Promise.all(Array.from({ length: 4 }, (_, i) => post(U.logi, `${base(o)}/manual-carrier-documents/${d2}/withdraw`, { request_key: `f9-w-${i}`, reason: 'Carrera' })))
    expect((await Promise.all(diff.map(async (r) => (await r.json()).changed))).filter(Boolean)).toHaveLength(1)
    expect((await withdrawals(o)).filter((w) => w.document_id === d2)).toHaveLength(1)

    // parallel restarts: same key -> one event; different keys -> exactly one winner, the rest are "not started"
    const p = await manualOrder('F9 Reinicio')
    await startPacking(p.o, p.docs[0])
    await budget('logi', 'restart', 4)
    const rs = await Promise.all(Array.from({ length: 4 }, () => post(U.logi, `${base(p.o)}/manual-packaging/restart`, { request_key: 'f9-r', reason: 'Carrera' })))
    expect(rs.every((r) => r.status() === 200)).toBe(true)
    expect(await restarts(p.o)).toHaveLength(1)
    const q = await manualOrder('F9 Reinicio 2')
    await startPacking(q.o, q.docs[0])
    await budget('logi', 'restart', 4)
    const rq = await Promise.all(Array.from({ length: 4 }, (_, i) => post(U.logi, `${base(q.o)}/manual-packaging/restart`, { request_key: `f9-rq-${i}`, reason: 'Carrera' })))
    expect(rq.filter((r) => r.status() === 200)).toHaveLength(1)
    expect(await restarts(q.o)).toHaveLength(1)

    // restart racing a template send: either order is acceptable, but the result must be consistent
    const c = await manualOrder('F9 Send vs Restart')
    await startPacking(c.o, c.docs[0])
    const ph = await photo(c.o, 'f9-photo')
    const before = metaCalls().length
    await budget('sup', 'psend')
    await budget('logi', 'restart')
    const [sendRes, restartRes] = await Promise.all([
      post(U.sup, `${base(c.o)}/manual-packaging/send`, { request_key: 'f9-send', evidence_id: ph }),
      post(U.logi, `${base(c.o)}/manual-packaging/restart`, { request_key: 'f9-race-r', reason: 'Carrera' }),
    ])
    const sentRows = (await pdisp(c.o)).filter((x) => x.status === 'sent')
    const status = (await pack(c.o)).status
    const sentCalls = metaCalls().length - before
    expect(sentCalls).toBe(sentRows.length)
    if (sentRows.length === 1) {
      // send won: the restart of a Procesado order is refused to Logistics and nothing was reverted
      expect(sendRes.status()).toBe(200)
      expect(status).toBe('processed')
      expect(restartRes.status()).toBe(409)
      expect(await restarts(c.o)).toHaveLength(0)
    } else {
      // restart won: the send never claimed a dispatch and nothing left to Meta
      expect(restartRes.status()).toBe(200)
      expect(status).toBe('restarted')
      expect(sendRes.status()).not.toBe(200)
      expect(sentCalls).toBe(0)
    }
  })

  test('F10 UI: per-receipt menu, confirmation with mandatory reason, packaging restart, visible history', async ({ browser }) => {
    setMode('ok')
    const { o, docs: [d1, d2] } = await manualOrder('F10 Interfaz', 2)
    const page = await (await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })).newPage()
    await login(page, seed.emails.sup)
    const drawer = await openDrawer(page, 'F10 Interfaz')
    const section = drawer.getByLabel('Seguimiento manual de otra agencia')
    await section.getByRole('button', { name: /Acciones de la boleta/ }).first().click()
    await section.getByRole('menuitem', { name: 'Retirar boleta' }).click()
    const dialog = section.getByRole('dialog', { name: 'Retirar boleta' })
    await expect(dialog.getByRole('button', { name: 'Confirmar retiro' })).toBeDisabled()
    await dialog.getByLabel('Motivo de corrección').fill('La boleta es de otro cliente')
    await dialog.getByRole('button', { name: 'Confirmar retiro' }).click()
    await expect(section.getByText('Boletas retiradas')).toBeVisible()
    await expect(section.getByText(/Motivo: La boleta es de otro cliente/)).toBeVisible()
    const rows = await withdrawals(o)
    expect(rows).toHaveLength(1)
    const kept = [d1, d2].filter((x) => x !== rows[0].document_id)[0]
    // the withdrawn receipt is no longer an option for packaging
    const select = drawer.getByLabel('Boleta logística')
    await expect(select.locator('option')).toHaveCount(2)
    await select.selectOption(kept)
    page.once('dialog', (dd) => dd.accept())
    await drawer.getByRole('button', { name: 'Iniciar embalaje manual' }).click()
    await expect(drawer.getByText('En embalaje')).toBeVisible()
    // restart from the packaging section
    await drawer.getByRole('button', { name: 'Reiniciar embalaje' }).click()
    const rd = drawer.getByRole('dialog', { name: 'Reiniciar embalaje' })
    await expect(rd.getByRole('button', { name: 'Confirmar reinicio' })).toBeDisabled()
    await rd.getByLabel('Motivo de corrección').fill('Elegí mal la boleta')
    await rd.getByRole('button', { name: 'Confirmar reinicio' }).click()
    // the transient notice may be lost when the panel reloads after the change; the durable history is the evidence
    await expect(drawer.getByText(/Motivo: Elegí mal la boleta/)).toBeVisible()
    expect((await pack(o)).status).toBe('restarted')
    await expect(drawer.getByLabel('Boleta logística')).toBeVisible()
    await page.context().close()
  })

  test('F11 UI: sent receipt asks Supervisor acknowledgement; Logistics only sees the review requirement', async ({ browser }) => {
    setMode('ok')
    const { o, docs: [d] } = await manualOrder('F11 Enviada UI')
    expect((await sendReceipt('sup', o, d, 'f11-send')).status()).toBe(200)
    const calls = metaCalls().length
    const lctx = await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })
    const lp = await lctx.newPage()
    await login(lp, seed.emails.logi)
    // routing: logistics only opens orders handed off to its stage
    await admin.from('conversation_routing').insert({ conversation_id: (await admin.from('order_confirmations').select('conversation_id').eq('id', o).single()).data.conversation_id, account_id: seed.account, stage: 'logistics' })
    const ld = await openDrawer(lp, 'F11 Enviada UI')
    const ls = ld.getByLabel('Seguimiento manual de otra agencia')
    await ls.getByRole('button', { name: /Acciones de la boleta/ }).click()
    await expect(ls.getByRole('menuitem', { name: 'Retirar boleta' })).toBeDisabled()
    await expect(ls.getByText(/requiere revisión de un Supervisor/)).toBeVisible()
    await lctx.close()
    const sctx = await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })
    const sp = await sctx.newPage()
    await login(sp, seed.emails.sup)
    const sd = await openDrawer(sp, 'F11 Enviada UI')
    const ss = sd.getByLabel('Seguimiento manual de otra agencia')
    await ss.getByRole('button', { name: /Acciones de la boleta/ }).click()
    await ss.getByRole('menuitem', { name: 'Retirar boleta' }).click()
    const dialog = ss.getByRole('dialog', { name: 'Retirar boleta' })
    await dialog.getByLabel('Motivo de corrección').fill('Boleta enviada por error')
    await dialog.getByRole('button', { name: 'Confirmar retiro' }).click()
    await expect(dialog.getByText(/no se puede deshacer/)).toBeVisible()
    expect(await withdrawals(o)).toHaveLength(0)
    await dialog.getByRole('checkbox').check()
    await dialog.getByRole('button', { name: 'Confirmar retiro' }).click()
    await expect(ss.getByText(/ya enviada al cliente/)).toBeVisible()
    expect(metaCalls().length).toBe(calls)
    await sctx.close()
  })

  test('F12 Pedidos confirmados shows the effective agency (Olva manual vs Shalom), desktop and mobile, nothing modified', async () => {
    const sh = await newOrder('F12 Shalom')
    const ol = await newOrder('F12 Olva')
    await admin.from('order_confirmations').update({ agency: 'Shalom' }).in('id', [sh, ol])
    await configureManual(U.sup, ol, 'Olva')
    const before = (await admin.from('order_confirmations').select('id,agency').in('id', [sh, ol])).data
    const modeBefore = (await admin.from('order_tracking_modes').select('order_id,tracking_mode,manual_agency_name').in('order_id', [sh, ol])).data
    const page = U.sup
    const urls = []
    page.on('request', (r) => { if (r.url().includes('/api/orders/confirmed?') || r.url().endsWith('/api/orders/confirmed')) urls.push(r.url()) })
    for (const [label, vp] of [['desktop', { width: 1600, height: 950 }], ['mobile', { width: 390, height: 844 }]]) {
      await page.setViewportSize(vp)
      await page.goto('/confirmed-orders')
      const olvaRow = page.getByRole('button', { name: 'Ver el pedido de F12 Olva' })
      await expect(olvaRow).toBeVisible()
      // the agency cell of the SAME list row: nearest ancestor of the customer name that holds an agency cell
      const cellOf = (name) => page.getByText(name, { exact: true }).first().locator('xpath=ancestor::*[.//*[@data-testid="order-agency"]][1]').getByTestId('order-agency').first()
      await expect(cellOf('F12 Olva')).toContainText('Seguimiento: Olva')
      await expect(cellOf('F12 Olva')).toContainText('Agencia comercial: Shalom')
      const shRow = page.getByRole('button', { name: 'Ver el pedido de F12 Shalom' })
      await expect(shRow).toBeVisible()
      await expect(cellOf('F12 Shalom')).toHaveText('Shalom')
      await page.screenshot({ path: `scripts/qa/olva-fix01/test-results-F/f12-list-${label}.png`, fullPage: true })
      await olvaRow.click()
      const dlg = page.getByRole('dialog', { name: /detalle/i })
      await expect(dlg.getByTestId('order-agency')).toContainText('Seguimiento: Olva')
      await expect(dlg.getByTestId('order-agency')).toContainText('Agencia comercial: Shalom')
      await page.screenshot({ path: `scripts/qa/olva-fix01/test-results-F/f12-detail-${label}.png`, fullPage: true })
    }
    await page.setViewportSize({ width: 1600, height: 950 })
    // the agency does not add per-row requests: the list is still loaded by the same endpoint, no per-order call
    expect(urls.every((u) => !/orders\/confirmed\/[0-9a-f-]{36}/.test(u))).toBe(true)
    expect((await admin.from('order_confirmations').select('id,agency').in('id', [sh, ol])).data).toEqual(before)
    expect((await admin.from('order_tracking_modes').select('order_id,tracking_mode,manual_agency_name').in('order_id', [sh, ol])).data).toEqual(modeBefore)
  })
}

if (phase === 'G') {
  test('G1 correction server flags OFF: both endpoints refuse, nothing changes, read-only history still works', async ({ browser }) => {
    const { o, docs: [d] } = await manualOrder('G1 Apagado')
    await startPacking(o, d)
    const spare = await uploadReceipt(U.sup, o, 'g1-spare')
    for (const who of ['sup', 'logi']) {
      const w = await post(U[who], `${base(o)}/manual-carrier-documents/${spare}/withdraw`, { request_key: `g1-w-${who}`, reason: 'x' })
      expect(w.status()).toBe(403)
      expect((await w.json()).error).toBe('manual_receipt_withdraw_not_enabled')
      const r = await post(U[who], `${base(o)}/manual-packaging/restart`, { request_key: `g1-r-${who}`, reason: 'x' })
      expect(r.status()).toBe(403)
      expect((await r.json()).error).toBe('manual_packaging_restart_not_enabled')
    }
    expect(await withdrawals(o)).toHaveLength(0)
    expect(await restarts(o)).toHaveLength(0)
    expect((await pack(o)).status).toBe('packing')
    expect((await U.sup.request.get(`${base(o)}/manual-corrections`)).status()).toBe(200)
    // UI: the actions exist (public flags in the build) but the server answer is explained and nothing changes
    const page = await (await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })).newPage()
    await login(page, seed.emails.sup)
    const drawer = await openDrawer(page, 'G1 Apagado')
    const section = drawer.getByLabel('Seguimiento manual de otra agencia')
    await section.getByRole('button', { name: /Acciones de la boleta/ }).first().click()
    await section.getByRole('menuitem', { name: 'Retirar boleta' }).click()
    const dialog = section.getByRole('dialog', { name: 'Retirar boleta' })
    await dialog.getByLabel('Motivo de corrección').fill('Prueba apagada')
    await dialog.getByRole('button', { name: 'Confirmar retiro' }).click()
    await expect(dialog.getByText(/Retirar boletas todavía no está habilitado\. No se cambió nada/)).toBeVisible()
    await drawer.getByRole('button', { name: 'Reiniciar embalaje' }).click()
    const rd = drawer.getByRole('dialog', { name: 'Reiniciar embalaje' })
    await rd.getByLabel('Motivo de corrección').fill('Prueba apagada')
    await rd.getByRole('button', { name: 'Confirmar reinicio' }).click()
    await expect(rd.getByText(/Reiniciar el embalaje todavía no está habilitado\. No se cambió el pedido/)).toBeVisible()
    expect(await withdrawals(o)).toHaveLength(0)
    expect(await restarts(o)).toHaveLength(0)
    expect(metaCalls()).toHaveLength(0)
    await page.context().close()
  })
}

if (phase === 'N') {
  // IMAGE QA, image built WITHOUT the two correction public flags (server flags ON): the correction UI must not exist.
  test('N1 image without the correction public flags: no «Retirar boleta» menu and no «Reiniciar embalaje» button, even with server flags ON', async ({ browser }) => {
    const { o, docs: [d] } = await manualOrder('N1 Sin banderas', 2)
    await startPacking(o, d)
    const page = await (await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })).newPage()
    await login(page, seed.emails.sup)
    const drawer = await openDrawer(page, 'N1 Sin banderas')
    const section = drawer.getByLabel('Seguimiento manual de otra agencia')
    await expect(section).toBeVisible()
    await expect(section.getByText('Boletas de transporte')).toBeVisible()
    await expect(section.getByRole('button', { name: /Acciones de la boleta/ })).toHaveCount(0)
    await expect(drawer.getByRole('button', { name: 'Reiniciar embalaje' })).toHaveCount(0)
    await expect(page.getByRole('menuitem', { name: 'Retirar boleta' })).toHaveCount(0)
    expect(await withdrawals(o)).toHaveLength(0)
    expect(await restarts(o)).toHaveLength(0)
    await page.context().close()
  })
}

if (phase === 'G') {
  test('S1 tracking selector in Pedidos confirmados: Shalom default, logistics switches to Otras agencias, effective agency shown, commercial cannot, refused after packaging starts', async ({ browser }) => {
    const o = await newOrder('S1 Selector')
    expect((await admin.from('order_tracking_modes').select('tracking_mode').eq('order_id', o).maybeSingle()).data).toBeNull() // Shalom default = no row
    const open = async (who, email) => {
      const page = await (await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })).newPage()
      await login(page, email)
      const drawer = await openDrawer(page, 'S1 Selector')
      return { page, section: drawer.getByLabel('Tipo de seguimiento'), drawer }
    }
    // commercial: has NO access to Pedidos confirmados by design (confirmed-orders.ts: only supervisor/logistics). The screen refuses
    // and the write endpoint refuses too; nothing changes.
    const cp = await (await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })).newPage()
    await login(cp, seed.emails.comm)
    await cp.goto('/confirmed-orders')
    await expect(cp.getByText('Tu área operativa no te da acceso a los pedidos confirmados.')).toBeVisible()
    await expect(cp.getByRole('button', { name: 'Ver el pedido de S1 Selector' })).toHaveCount(0)
    const cr = await post(U.comm, `${base(o)}/tracking-mode/configure`, { tracking_mode: 'manual', manual_agency_name: 'Olva Comercial' })
    expect([403, 404], await cr.text()).toContain(cr.status())
    expect((await admin.from('order_tracking_modes').select('tracking_mode').eq('order_id', o).maybeSingle()).data).toBeNull()
    await cp.context().close()
    // logistics: switches to manual Olva
    const l = await open('logi', seed.emails.logi)
    await l.section.getByLabel('Otras agencias — Seguimiento manual').check()
    await l.section.getByLabel('Nombre de la agencia').fill('Olva Courier')
    l.page.once('dialog', (d) => d.accept())
    await l.section.getByRole('button', { name: 'Guardar modalidad' }).click()
    await expect.poll(async () => (await admin.from('order_tracking_modes').select('tracking_mode,manual_agency_name').eq('order_id', o).maybeSingle()).data).toMatchObject({ tracking_mode: 'manual', manual_agency_name: 'Olva Courier' })
    await l.page.context().close()
    // effective agency is shown in Pedidos confirmados
    const v = await open('sup', seed.emails.sup)
    await expect(v.drawer.getByTestId('order-agency')).toContainText('Seguimiento: Olva Courier')
    await v.page.context().close()
    // after packaging starts the mode cannot change
    const d = await uploadReceipt(U.sup, o, 'g-s1-receipt')
    await startPacking(o, d)
    const r = await post(U.sup, `${base(o)}/tracking-mode/configure`, { tracking_mode: 'shalom', manual_agency_name: null })
    expect(r.status()).toBe(409)
    expect((await admin.from('order_tracking_modes').select('tracking_mode').eq('order_id', o).maybeSingle()).data.tracking_mode).toBe('manual')
    expect(metaCalls()).toHaveLength(0)
  })
}

if (phase === 'G') {
  // POST-FIX-02: quick reply that marks "Pago pendiente" 24 h. Server rules through the real route, Postgres and the simulated Meta transport.
  test('S2 quick reply payment marker: only a flagged, unedited quick reply, after a confirmed send; failed/other/foreign never mark; resend resets; roles', async () => {
    const mkConv = async (name) => {
      phoneSeq += 1
      const c = await admin.from('contacts').insert({ account_id: seed.account, user_id: seed.sup, phone: String(phoneSeq), name }).select('id').single()
      const cv = await admin.from('conversations').insert({ account_id: seed.account, user_id: seed.sup, contact_id: c.data.id }).select('id').single()
      return cv.data.id
    }
    const qr = async (acct, title, text, flagged, kind = 'text') => (await admin.from('quick_replies').insert({
      account_id: acct, user_id: seed.sup, title, kind, content_text: kind === 'text' ? text : null, mark_payment_pending: flagged,
    }).select('id').single()).data.id
    const marker = async (conv) => (await admin.from('commercial_payment_pending').select('sent_at,expires_at').eq('account_id', seed.account).eq('conversation_id', conv)).data
    const send = (conv, text, quickReplyId) => U.sup.request.post('/api/whatsapp/send', { data: { conversation_id: conv, message_type: 'text', content_text: text, ...(quickReplyId ? { quick_reply_id: quickReplyId } : {}) } })
    const TEXT = 'Yape 999 000 111 — S2'
    const good = await qr(seed.account, 'S2 Metodos', TEXT, true)
    const plain = await qr(seed.account, 'S2 plano', 'otro texto', false)
    const foreign = await qr(seed.outAccount, 'S2 ajeno', TEXT, true)
    const base = metaCalls().length

    // 1) flagged + unedited + confirmed send -> marker, TTL = sent_at + 24h
    const c1 = await mkConv('S2 uno')
    expect((await send(c1, TEXT, good)).status()).toBe(200)
    const m1 = await marker(c1)
    expect(m1).toHaveLength(1)
    expect(Date.parse(m1[0].expires_at) - Date.parse(m1[0].sent_at)).toBe(24 * 3600 * 1000)
    expect(metaCalls().length - base).toBe(1)
    // 2) trim-equal text still counts; edited text does not
    const c2 = await mkConv('S2 dos')
    expect((await send(c2, `  ${TEXT}  `, good)).status()).toBe(200)
    expect(await marker(c2)).toHaveLength(1)
    const c3 = await mkConv('S2 tres')
    expect((await send(c3, `${TEXT} gracias`, good)).status()).toBe(200)
    expect(await marker(c3)).toHaveLength(0)
    // 3) unflagged, foreign-account and unknown ids never mark; no id never marks
    const c4 = await mkConv('S2 cuatro')
    for (const id of [plain, foreign, '00000000-0000-4000-8000-000000000000', undefined]) {
      expect((await send(c4, id === plain ? 'otro texto' : TEXT, id)).status()).toBe(200)
    }
    expect(await marker(c4)).toHaveLength(0)
    // 4) failed send neither creates nor renews
    const c5 = await mkConv('S2 cinco')
    setMode('reject')
    const failed = await send(c5, TEXT, good)
    expect(failed.status()).toBeGreaterThanOrEqual(400)
    expect(await marker(c5)).toHaveLength(0)
    const before = await marker(c1)
    expect((await send(c1, TEXT, good)).status()).toBeGreaterThanOrEqual(400)
    expect(await marker(c1)).toEqual(before)
    setMode('ok')
    // 5) resend resets the window and keeps a single row
    await sleep(1100)
    expect((await send(c1, TEXT, good)).status()).toBe(200)
    const after = await marker(c1)
    expect(after).toHaveLength(1)
    expect(Date.parse(after[0].expires_at)).toBeGreaterThan(Date.parse(before[0].expires_at))
    // 6) a marker write failure never turns a confirmed send into an error: covered by the unit test (quick-reply-payment-marker.test.ts)
    // 7) who may change the flag: only owner/admin/supervisor of the account, server-side
    const flip = (who, id, value) => U[who].request.patch(`/api/quick-replies/${id}`, { data: { mark_payment_pending: value } })
    expect((await flip('logi', plain, true)).status()).toBe(403)
    expect((await flip('comm', plain, true)).status()).toBe(403)
    expect((await flip('out', plain, true)).status()).toBeGreaterThanOrEqual(400)
    expect((await admin.from('quick_replies').select('mark_payment_pending').eq('id', plain).single()).data.mark_payment_pending).toBe(false)
    expect((await flip('sup', plain, true)).status()).toBe(200)
    expect((await admin.from('quick_replies').select('mark_payment_pending').eq('id', plain).single()).data.mark_payment_pending).toBe(true)
    // editing a flagged reply as a non-privileged agent clears the flag (the text it vouched for changed)
    expect((await U.logi.request.patch(`/api/quick-replies/${plain}`, { data: { content_text: 'cambiado' } })).status()).toBe(200)
    expect((await admin.from('quick_replies').select('mark_payment_pending').eq('id', plain).single()).data.mark_payment_pending).toBe(false)
    // only text replies can carry it
    const inter = await qr(seed.account, 'S2 interactiva', null, false, 'interactive')
    expect((await flip('sup', inter, true)).status()).toBe(400)
    // account isolation: the supervisor cannot flag another account's quick reply
    expect((await flip('sup', foreign, false)).status()).toBe(404)
    // the foreign quick reply was never flipped nor used
    expect((await admin.from('quick_replies').select('mark_payment_pending').eq('id', foreign).single()).data.mark_payment_pending).toBe(true)
  })
}
