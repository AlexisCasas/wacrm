// SHALOM-VR QA-01 · all four server gates ON. Real browser, Next routes, Auth, RLS, Storage and PostgreSQL; WhatsApp simulated by meta-mock.
import { test, expect, request as pwRequest } from '@playwright/test'
import fs from 'node:fs'
import { metaCalls, blockedCalls, setMode, sha256 } from '../olva-fix01/common.mjs'
import {
  admin, seed, base, sql, sqlAdmin, must, key, jpeg, guide, actor, accountSetup, mkOrder, validateV1, vr, sendVoucher, stage, action, preview, review,
  versions, activate, authorizeDestination, candidate, snapshot, evidence, anonymousId,
} from './lib.mjs'

const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })

test.beforeAll(async () => { setMode('ok'); await accountSetup() })

const docsOf = (s) => s.documents.map((d) => `${d.version}:${d.status}`)
const voucherObjects = (orderId) => Number(sql(`select count(*) from storage.objects where bucket_id='order-docs' and name like '%/orders/${orderId}/vouchers/%'`))
const refused = async (response, reason) => {
  const body = await response.json().catch(() => ({}))
  expect(response.status(), JSON.stringify(body)).toBeGreaterThanOrEqual(400)
  expect(response.status(), JSON.stringify(body)).toBeLessThan(500)
  if (reason) expect(body.error).toBe(reason)
  return body
}
const ok = async (response) => {
  expect(response.status(), await response.text()).toBeLessThan(300)
  return response.json()
}

test('VRQ-01 account flag OFF with server gates ON: nothing can be staged and the order is intact', async ({ browser }) => {
  await accountSetup({ replacement: false, destination: false })
  const a = await actor(browser, 'logistics')
  const id = await mkOrder('VR Flag Apagado')
  await validateV1(a.page, id)
  const before = snapshot(id)
  const p = await preview(a.page, id)
  expect(p.staging_enabled).toBe(false)
  await refused(await stage(a.page, id), 'feature_disabled')
  expect(snapshot(id)).toEqual(before)
  expect(voucherObjects(id)).toBe(1)
  await accountSetup()
})

test('VRQ-02 logistics replaces V1 by V2 and V3 on a validated voucher order without moving its state', async ({ browser }, info) => {
  const a = await actor(browser, 'logistics')
  const id = await mkOrder('VR Mismo Destino')
  await validateV1(a.page, id)
  const before = snapshot(id)
  const v2 = await candidate(a.page, id, { label: 'v2' })
  expect(snapshot(id)).toEqual(before) // staging + review never touch the live order
  expect((await ok(await activate(a.page, id, v2.id))).changed).toBe(true)
  const v3 = await candidate(a.page, id, { label: 'v3' })
  await ok(await activate(a.page, id, v3.id))
  const after = snapshot(id)
  await evidence(info, 'before-after', { before, after })
  expect(after.logistics.status).toBe('voucher_validated')
  expect(after.logistics.voucher_document_id).toBe(v3.id)
  expect(docsOf(after)).toEqual(['1:superseded', '2:superseded', '3:validated'])
  expect(after.shipment).toMatchObject({ number: v3.number, iv: 3 })
  expect(after.order).toEqual(before.order)
  expect(after.financials).toEqual(before.financials)
  expect(after.payments).toBe(before.payments)
})

test('VRQ-02 packing order: replacement keeps the packing state', async ({ browser }) => {
  const a = await actor(browser, 'logistics')
  const id = await mkOrder('VR En Embalaje')
  await validateV1(a.page, id)
  await ok(await a.page.request.post(`${base(id)}/packaging`, { data: { action: 'start' } }))
  const v2 = await candidate(a.page, id)
  await ok(await activate(a.page, id, v2.id))
  const after = snapshot(id)
  expect(after.logistics.status).toBe('packing')
  expect(after.logistics.voucher_document_id).toBe(v2.id)
})

test('VRQ-03 processed voucher_direct order: guide change is Supervisor only; state and original notice link preserved', async ({ browser }, info) => {
  const logi = await actor(browser, 'logistics')
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('VR Procesado Directo', { direct: true })
  await validateV1(logi.page, id)
  await ok(await sendVoucher(logi.page, id))
  const before = snapshot(id)
  expect(before.logistics).toMatchObject({ status: 'ready_for_dispatch', packaging_mode: 'voucher_direct' })
  expect((await preview(logi.page, id)).staging_enabled).toBe(true) // Logistics may replace the file here
  const v2 = await candidate(sup.page, id)
  await refused(await activate(logi.page, id, v2.id), 'supervisor_required') // but never change the guide
  await ok(await activate(sup.page, id, v2.id))
  const after = snapshot(id)
  await evidence(info, 'before-after', { before, after })
  expect(after.logistics.status).toBe('ready_for_dispatch')
  expect(after.logistics.ready_via_voucher_dispatch_id).toBe(before.logistics.ready_via_voucher_dispatch_id)
  expect(after.logistics.voucher_document_id).toBe(v2.id)
  expect(after.dispatches).toEqual(before.dispatches)
  expect(sql(`select set_config('request.jwt.claims', json_build_object('sub','${sup.id}','role','authenticated')::text, false); select public.order_voucher_notice_sent('${seed.account}','${id}')`).split('\n').at(-1)).toBe('t')
})

test('VRQ-04 new destination without authorization: activation refused and nothing changes', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('VR Sin Autorizacion')
  await validateV1(sup.page, id)
  const v2 = await candidate(sup.page, id, { reason: 'customer_change', destination: 'Trujillo' })
  const before = snapshot(id)
  await refused(await activate(sup.page, id, v2.id), 'destination_change_requires_separate_approval')
  expect(snapshot(id)).toEqual(before)
})

test('VRQ-05 authorization with a short reason or without customer declaration is rejected with zero writes', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('VR Motivo Corto')
  await validateV1(sup.page, id)
  const v2 = await candidate(sup.page, id, { reason: 'customer_change', destination: 'Trujillo' })
  const before = snapshot(id)
  await refused(await authorizeDestination(sup.page, id, v2.id, { reason: 'corto' }), 'reason_and_customer_ack_required')
  await refused(await authorizeDestination(sup.page, id, v2.id, { customer_confirmed: false }), 'reason_and_customer_ack_required')
  await refused(await authorizeDestination(sup.page, id, v2.id, { customer_confirmed: 'true' }), 'reason_and_customer_ack_required')
  expect(snapshot(id)).toEqual(before)
})

test('VRQ-06 authorization by logistics, commercial, viewer, anonymous or another account writes nothing', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const logi = await actor(browser, 'logistics')
  const comm = await actor(browser, 'commercial')
  const viewer = await actor(browser, 'viewer')
  const id = await mkOrder('VR Rol Denegado')
  await validateV1(sup.page, id)
  const v2 = await candidate(sup.page, id, { reason: 'customer_change', destination: 'Trujillo' })
  const v = await versions(sup.page, id, v2.id)
  const before = snapshot(id)
  await refused(await authorizeDestination(logi.page, id, v2.id, {}, v), 'supervisor_required')
  await refused(await authorizeDestination(comm.page, id, v2.id, {}, v))
  await refused(await authorizeDestination(viewer.page, id, v2.id, {}, v))
  const anon = await pwRequest.newContext({ baseURL: 'http://127.0.0.1:3100' })
  expect((await anon.post(`${vr(id)}/${v2.id}`, { data: { action: 'authorize_destination' } })).status()).toBe(401)
  const outsider = await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })
  const out = await outsider.newPage()
  const { login } = await import('../olva-fix01/common.mjs')
  await login(out, seed.emails.out)
  await refused(await authorizeDestination(out, id, v2.id, {}, v))
  // the RPC itself is not executable by a signed-in browser role
  expect(sql(`select has_function_privilege('authenticated','public.authorize_shalom_voucher_destination(uuid,uuid,uuid,uuid,integer,integer,integer,text,boolean)','execute')`)).toBe('f')
  expect(snapshot(id)).toEqual(before)
})

test('VRQ-07 a correct authorization is one append-only row and neither activates nor edits the order', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('VR Autoriza')
  await validateV1(sup.page, id)
  const v2 = await candidate(sup.page, id, { reason: 'customer_change', destination: 'Trujillo' })
  const before = snapshot(id)
  const first = await ok(await authorizeDestination(sup.page, id, v2.id))
  expect(first).toMatchObject({ changed: true, activated: false })
  expect((await ok(await authorizeDestination(sup.page, id, v2.id))).changed).toBe(false)
  expect(snapshot(id)).toEqual({ ...before, authorizations: 1 })
  expect(() => sql(`update public.order_voucher_destination_authorizations set reason='otro motivo distinto' where order_id='${id}'`)).toThrow()
  expect(() => sql(`delete from public.order_voucher_destination_authorizations where order_id='${id}'`)).toThrow()
})

for (const change of ['candidate review', 'logistics version', 'guide']) {
  test(`VRQ-08 an authorization is useless after the ${change} changes`, async ({ browser }) => {
    const sup = await actor(browser, 'supervisor')
    const id = await mkOrder(`VR Caduca ${change}`)
    await validateV1(sup.page, id)
    const v2 = await candidate(sup.page, id, { reason: 'customer_change', destination: 'Trujillo' })
    const old = await versions(sup.page, id, v2.id)
    await ok(await authorizeDestination(sup.page, id, v2.id))
    if (change === 'candidate review') await ok(await review(sup.page, id, v2.id, { ...guide(), destination: 'Trujillo', version: old.candidate_version }))
    if (change === 'logistics version') sql(`update public.order_logistics set version=version+1 where order_id='${id}'`)
    if (change === 'guide') {
      const g = guide()
      expect(sql(`select public.correct_order_shipment_identifier('${seed.account}','${sup.id}','${id}','${g.number}','${g.code}',${old.shipment_version},now())->>'ok'`)).toBe('true')
    }
    const before = snapshot(id)
    await refused(await activate(sup.page, id, v2.id, old))
    await refused(await activate(sup.page, id, v2.id), 'destination_change_requires_separate_approval')
    expect(snapshot(id)).toEqual(before)
  })
}

test('VRQ-09 + VRQ-16 authorized activation changes only the destination (audited), never agency, department, price or payments', async ({ browser }, info) => {
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('VR Destino Autorizado')
  await validateV1(sup.page, id)
  const v2 = await candidate(sup.page, id, { reason: 'wrong_destination', destination: 'Arequipa' })
  await ok(await authorizeDestination(sup.page, id, v2.id))
  const before = snapshot(id)
  const body = await ok(await action(sup.page, id, v2.id, { action: 'activate', ...(await versions(sup.page, id, v2.id)), agency: 'Otra', department: 'Piura', price: 1, destination: 'Cusco' }))
  expect(body).toMatchObject({ destination_changed: true, guide_changed: true })
  const after = snapshot(id)
  await evidence(info, 'before-after', { before, after })
  expect(after.order).toEqual({ ...before.order, destination: 'Arequipa' })
  expect(after.edits).toBe(before.edits + 1)
  expect(Object.keys(JSON.parse(sql(`select changes from public.order_edits where order_id='${id}'`)))).toEqual(['destination'])
  expect(after.financials).toEqual(before.financials)
  expect(after.payments).toBe(before.payments)
  expect(after.logistics.voucher_document_id).toBe(v2.id)
  expect(after.shipment).toMatchObject({ number: v2.number, iv: before.shipment.iv + 1 })
})

test('VRQ-10 a failure at the last step of the activation rolls back destination, voucher, guide and audit', async ({ browser }, info) => {
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('VR Fallo Simulado')
  await validateV1(sup.page, id)
  const v2 = await candidate(sup.page, id, { reason: 'customer_change', destination: 'Tacna' })
  await ok(await authorizeDestination(sup.page, id, v2.id))
  const before = snapshot(id)
  sqlAdmin(`create or replace function public.qa_boom() returns trigger language plpgsql as $f$ begin raise exception 'qa_injected_failure'; end $f$;
       create trigger qa_boom before insert on public.order_voucher_replacement_events for each row when (new.event_type='activated') execute function public.qa_boom()`)
  try {
    const r = await activate(sup.page, id, v2.id)
    expect(r.status(), await r.text()).toBeGreaterThanOrEqual(400)
    const after = snapshot(id)
    await evidence(info, 'after-failure', { before, after })
    expect(after).toEqual(before)
  } finally {
    sqlAdmin('drop trigger qa_boom on public.order_voucher_replacement_events; drop function public.qa_boom()')
  }
  await ok(await activate(sup.page, id, v2.id))
})

test('VRQ-11 two operators: five rounds of simultaneous activation and staging give exactly one effect each', async ({ browser }, info) => {
  const sup = await actor(browser, 'supervisor')
  const logi = await actor(browser, 'logistics')
  const rounds = []
  for (let i = 0; i < 5; i += 1) {
    const id = await mkOrder(`VR Carrera ${i}`)
    await validateV1(logi.page, id)
    const staged = await Promise.all([stage(logi.page, id, { bytes: jpeg('race-a') }), stage(sup.page, id, { bytes: jpeg('race-b') })])
    expect(staged.map((r) => r.status()).sort()).toEqual([201, 409])
    expect(voucherObjects(id)).toBe(2) // V1 + the single candidate: the loser's upload was removed
    const cid = (await staged.find((r) => r.status() === 201).json()).candidate.id
    await ok(await review(logi.page, id, cid, guide()))
    const v = await versions(logi.page, id, cid)
    const both = await Promise.all([activate(logi.page, id, cid, v), activate(sup.page, id, cid, v)])
    const bodies = await Promise.all(both.map(async (r) => ({ status: r.status(), body: await r.json() })))
    rounds.push(bodies)
    expect(bodies.filter((r) => r.body.changed === true)).toHaveLength(1)
    expect(bodies.every((r) => r.status === 200 || r.status === 409)).toBe(true)
    const s = snapshot(id)
    expect(s.activations).toBe(1)
    expect(docsOf(s)).toEqual(['1:superseded', '2:validated'])
    const replay = await ok(await activate(sup.page, id, cid, v))
    expect(replay.changed).toBe(false)
    expect(snapshot(id)).toEqual(s)
  }
  await evidence(info, 'rounds', rounds)
})

const blockedStates = {
  'in transit': (id) => sql(`update public.order_shipments set logistic_status='in_transit' where order_id='${id}'`),
  'at destination': (id) => sql(`update public.order_shipments set logistic_status='at_destination', destination_episode=1, destination_entered_at=now() where order_id='${id}'`),
  delivered: (id) => sql(`update public.order_shipments set logistic_status='delivered', tracking_state='delivered', next_poll_at=null, claim_token=null, lease_until=null where order_id='${id}'`),
  cancelled: (id, u) => sql(`insert into public.order_cancellations(account_id,order_id,reason,actor_user_id,actor_name) values('${seed.account}','${id}','QA','${u}','QA')`),
  finalized: (id) => sql(`insert into public.order_finalizations(order_id,account_id,finalized_at,source) values('${id}','${seed.account}',now(),'qa_simulation')`),
  'manually delivered': (id) => sql(`insert into public.order_manual_deliveries(order_id,account_id,delivered_at,delivered_by_name) values('${id}','${seed.account}',now(),'QA')`),
  'message sending': (id, u) => dispatchRow(id, u, 'sending'),
  'message uncertain': (id, u) => dispatchRow(id, u, 'uncertain'),
}
function dispatchRow(id, u, status) {
  sql(`insert into public.order_customer_template_dispatches(account_id,order_id,voucher_document_id,kind,status,conversation_id,template_name,template_language,actor_user_id)
       select '${seed.account}','${id}',l.voucher_document_id,'summary','${status}',o.conversation_id,'qa_voucher','es','${u}'
       from public.order_logistics l join public.order_confirmations o on o.id=l.order_id where l.order_id='${id}'`)
}
for (const [label, apply] of Object.entries(blockedStates)) {
  test(`VRQ-12 blocked when ${label}: no activation, no new candidate, tracking not reset`, async ({ browser }) => {
    const sup = await actor(browser, 'supervisor')
    const id = await mkOrder(`VR Bloqueo ${label}`)
    await validateV1(sup.page, id)
    const v2 = await candidate(sup.page, id)
    const v = await versions(sup.page, id, v2.id)
    apply(id, sup.id)
    const before = snapshot(id)
    await refused(await activate(sup.page, id, v2.id, v))
    expect((await preview(sup.page, id)).activation_enabled).toBe(false)
    expect(snapshot(id)).toEqual(before)
    await ok(await action(sup.page, id, v2.id, { action: 'withdraw', expected_version: v.candidate_version }))
    await refused(await stage(sup.page, id))
    expect(snapshot(id)).toEqual(before)
  })
}

test('VRQ-13 duplicate guide, missing file, altered file and wrong account are rejected and V1 stays', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const other = await mkOrder('VR Guia Ajena')
  const taken = await validateV1(sup.page, other)
  const id = await mkOrder('VR Rechazos')
  await validateV1(sup.page, id)
  const before = snapshot(id)
  const s = await ok(await stage(sup.page, id, { bytes: jpeg('rej') }))
  const cid = s.candidate.id
  await refused(await review(sup.page, id, cid, { number: taken.number, code: taken.code }), 'guide_in_use')
  const g = guide()
  await ok(await review(sup.page, id, cid, g))
  const v = await versions(sup.page, id, cid)
  const path = sql(`select storage_path from public.order_voucher_replacement_candidates where id='${cid}'`)
  must(await admin.storage.from('order-docs').update(path, jpeg('tampered'), { contentType: 'image/jpeg', upsert: true }))
  await refused(await activate(sup.page, id, cid, v), 'candidate_file_changed')
  must(await admin.storage.from('order-docs').remove([path]))
  await refused(await activate(sup.page, id, cid, v), 'candidate_file_missing')
  const outsider = await browser.newContext({ baseURL: 'http://127.0.0.1:3100' })
  const out = await outsider.newPage()
  const { login } = await import('../olva-fix01/common.mjs')
  await login(out, seed.emails.out)
  await refused(await activate(out, id, cid, v))
  await refused(await out.request.get(`${vr(id)}/${cid}/url`))
  await refused(await out.request.get(vr(id)))
  expect(snapshot(id)).toEqual(before)
})

test('STORAGE real HTTP upload: type, size, idempotency, cleanup of rejected files, private signed access', async ({ browser }) => {
  const a = await actor(browser, 'logistics')
  const id = await mkOrder('VR Storage')
  const v1 = await validateV1(a.page, id)
  await refused(await stage(a.page, id, { bytes: Buffer.from('plain text pretending'), name: 'x.jpg' }), 'unsupported_file_type')
  await refused(await stage(a.page, id, { bytes: Buffer.concat([jpeg('big'), Buffer.alloc(8 * 1024 * 1024)]) }), 'file_too_large')
  await refused(await stage(a.page, id, { bytes: v1.bytes }), 'same_as_current')
  expect(voucherObjects(id)).toBe(1)
  const requestKey = key('idem')
  const bytes = jpeg('idem')
  const first = await stage(a.page, id, { bytes, requestKey })
  expect(first.status()).toBe(201)
  const again = await stage(a.page, id, { bytes, requestKey })
  expect(again.status()).toBe(200)
  expect((await again.json()).created).toBe(false)
  await refused(await stage(a.page, id, { bytes: jpeg('other'), requestKey }), 'request_key_conflict')
  expect(voucherObjects(id)).toBe(2)
  const cid = (await first.json()).candidate.id
  const signed = await ok(await a.page.request.get(`${vr(id)}/${cid}/url`))
  expect(sha256(Buffer.from(await (await fetch(signed.url)).arrayBuffer()))).toBe(sha256(bytes))
  const path = sql(`select storage_path from public.order_voucher_replacement_candidates where id='${cid}'`)
  expect((await fetch(`${process.env.NEXT_PUBLIC_SUPABASE_URL}/storage/v1/object/public/order-docs/${path}`)).ok).toBe(false)
  await refused(await a.page.request.get(`${vr(id)}/${anonymousId()}/url`), 'not_found')
})

test('DEST-150 destination limit: 150 characters reviewed and authorized, 151 rejected by the API', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('VR Limite')
  await validateV1(sup.page, id)
  const s = await ok(await stage(sup.page, id, { reason: 'customer_change' }))
  const cid = s.candidate.id
  await refused(await review(sup.page, id, cid, { ...guide(), destination: 'D'.repeat(151) }), 'invalid_identifiers')
  await ok(await review(sup.page, id, cid, { ...guide(), destination: 'D'.repeat(150) }))
  await ok(await authorizeDestination(sup.page, id, cid))
  await ok(await activate(sup.page, id, cid))
  expect(snapshot(id).order.destination).toBe('D'.repeat(150))
})

test('VRQ-14 + VRQ-17 V1 notice is history; V2/V3 are pending and a manual send delivers exactly the current voucher once', async ({ browser }, info) => {
  const logi = await actor(browser, 'logistics')
  const id = await mkOrder('VR Reenvio')
  const v1 = await validateV1(logi.page, id)
  await ok(await sendVoucher(logi.page, id))
  const sentV1 = snapshot(id)
  const calls = metaCalls().length
  const v2 = await candidate(logi.page, id, { label: 'v2' })
  await ok(await activate(logi.page, id, v2.id))
  expect(metaCalls().length).toBe(calls) // activating never sends
  expect((await preview(logi.page, id)).approved_notice_pending).toBe(true)
  const v3 = await candidate(logi.page, id, { label: 'v3' })
  await ok(await activate(logi.page, id, v3.id))
  expect(snapshot(id).dispatches).toEqual(sentV1.dispatches)

  const both = await Promise.all([sendVoucher(logi.page, id), sendVoucher(logi.page, id)])
  const bodies = await Promise.all(both.map(async (r) => ({ status: r.status(), body: await r.json() })))
  await evidence(info, 'send-v3', bodies)
  expect(bodies.map((b) => b.status).sort(), JSON.stringify(bodies)).toEqual([200, 409])
  const sent = metaCalls().slice(calls)
  expect(sent).toHaveLength(1)
  expect(sent[0].header.sha256).toBe(sha256(v3.bytes))
  expect(sent[0].header.sha256).not.toBe(sha256(v1.bytes))
  const after = snapshot(id)
  expect(after.dispatches).toEqual([...sentV1.dispatches, { doc: v3.id, kind: 'voucher', status: 'sent' }])
  expect(after.logistics.status).toBe(sentV1.logistics.status)
  expect((await preview(logi.page, id)).approved_notice_pending).toBe(false)
})

async function drawer(page, name) {
  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: `Ver el pedido de ${name}` }).click()
  const d = page.getByRole('dialog', { name: /detalle/i })
  await expect(d.getByRole('button', { name: /^(Enviar voucher|Voucher enviado|Reintentar voucher)$/ })).toBeVisible({ timeout: 30_000 })
  return d
}
const shot = (target, file) => target.screenshot({ path: `${SHOTS}/${file}.png`, animations: 'disabled' })

test('UI-01 browser: upload, review, authorize destination, activate and send V2 from the order drawer', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const { page } = sup
  page.on('dialog', (d) => void d.accept())
  const name = `VR Pantalla ${Date.now()}`
  const id = await mkOrder(name)
  await validateV1(page, id)
  const d = await drawer(page, name)
  const section = d.getByRole('region', { name: 'Corrección de voucher Shalom' })
  await expect(section).toBeVisible()
  await shot(d, 'vr-1-solicitar')
  await section.getByRole('button', { name: 'Reemplazar voucher' }).click()
  const upload = page.getByRole('dialog', { name: 'Reemplazar voucher' })
  await upload.locator('select').selectOption('customer_change')
  const bytes = jpeg('ui')
  await upload.locator('input[type=file]').setInputFiles({ name: 'voucher-ui.jpg', mimeType: 'image/jpeg', buffer: bytes })
  await upload.getByRole('button', { name: 'Guardar candidato' }).click()
  await expect(section.getByText('Voucher candidato pendiente de revisión')).toBeVisible({ timeout: 30_000 })
  await shot(d, 'vr-2-candidato')
  await section.getByRole('button', { name: 'Revisar guía' }).click()
  const form = page.getByRole('dialog', { name: 'Revisar guía' })
  const g = guide()
  await form.getByLabel('Número Shalom').fill(g.number)
  await form.getByLabel('Código Shalom').fill(g.code)
  await expect(form.getByLabel('Destino del nuevo voucher')).toHaveAttribute('maxlength', '150')
  await form.getByLabel('Destino del nuevo voucher').fill('Chiclayo')
  // never prefilled from V1, and the review cannot be saved without it
  await expect(form.getByLabel('DNI del destinatario')).toHaveValue('')
  await expect(form.getByRole('button', { name: 'Guardar revisión' })).toBeDisabled()
  await form.getByLabel('DNI del destinatario').fill('12345678')
  await form.getByRole('button', { name: 'Guardar revisión' }).click()
  await expect(section.getByText('Un Supervisor debe autorizar el cambio de destino antes de activar V2.')).toBeVisible({ timeout: 30_000 })
  await expect(section.getByRole('button', { name: 'Activar V2' })).toHaveCount(0)
  await shot(d, 'vr-3-requiere-autorizacion')
  await section.getByRole('button', { name: 'Autorizar cambio de destino' }).click()
  const auth = page.getByRole('dialog', { name: 'Autorizar cambio de destino' })
  await auth.getByRole('textbox').fill('Cliente pidió recoger en otra ciudad')
  await auth.getByRole('checkbox').check()
  await shot(auth, 'vr-4-autorizacion')
  await auth.getByRole('button', { name: 'Registrar autorización' }).click()
  await expect(section.getByRole('button', { name: 'Activar V2' })).toBeVisible({ timeout: 30_000 })
  await section.getByRole('button', { name: 'Activar V2' }).click()
  await expect(section.getByText('Voucher corregido vigente')).toBeVisible({ timeout: 30_000 })
  await shot(d, 'vr-5-activado')
  const calls = metaCalls().length
  await d.getByRole('button', { name: 'Enviar voucher', exact: true }).click()
  await expect(d.getByRole('button', { name: 'Voucher enviado', exact: true })).toBeVisible({ timeout: 30_000 })
  expect(metaCalls().slice(calls).map((c) => c.header.sha256)).toEqual([sha256(bytes)])
  // the correction card must stop saying "pending" without reopening the order
  await expect(section.getByText('El voucher corregido ya cuenta con un aviso de envío confirmado.')).toBeVisible({ timeout: 30_000 })
  await shot(d, 'vr-6-v2-enviado')
  expect(snapshot(id).order.destination).toBe('Chiclayo')
})

test('VRQ-15 screen and API hide or reject actions for users without permission', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const logi = await actor(browser, 'logistics')
  const name = `VR Permisos ${Date.now()}`
  const id = await mkOrder(name, { direct: true })
  await validateV1(sup.page, id)
  await ok(await sendVoucher(sup.page, id))
  const p = await preview(logi.page, id)
  expect(p).toMatchObject({ staging_enabled: true, review_enabled: false, activation_enabled: false })
  for (const role of ['commercial', 'viewer']) {
    const u = await actor(browser, role)
    await refused(await u.page.request.get(vr(id)))
    await refused(await stage(u.page, id))
  }
  const anon = await pwRequest.newContext({ baseURL: 'http://127.0.0.1:3100' })
  expect((await anon.get(vr(id))).status()).toBe(401)
  const cross = await sup.page.request.post(vr(id), { headers: { 'sec-fetch-site': 'cross-site' }, data: {} })
  expect(cross.status()).toBe(403)
  expect(snapshot(id).activations).toBe(0)
})

test('NET no Shalom request was attempted by the application', async () => {
  expect(blockedCalls().filter((c) => /shalom/i.test(c.host))).toEqual([])
})
