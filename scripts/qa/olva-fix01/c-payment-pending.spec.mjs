// PHASE C: "Pago pendiente 24 h" with the REAL Flow engine (POST /api/flows/:id/start), real Auth/RLS/PostgreSQL,
// real browser Inbox, and a simulated WhatsApp transport (meta-mock.cjs). No customer, no production data.
import { test, expect } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import { admin, seed, login, setMode, metaCalls, blockedCalls, url } from './common.mjs'

test.describe.configure({ mode: 'serial' })
const P = seed.pp
const DAY = 24 * 3600 * 1000
const marker = async (conv) => (await admin.from('commercial_payment_pending').select('*').eq('conversation_id', conv).maybeSingle()).data
const startFlow = (page, flow, conv) => page.request.post(`/api/flows/${flow}/start`, { data: { conversation_id: conv } })
const rowOf = (page, name) => page.getByRole('button').filter({ hasText: name })
async function asUser(email) {
  const c = createClient(url, process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY, { auth: { persistSession: false } })
  const { error } = await c.auth.signInWithPassword({ email, password: seed.password })
  if (error) throw error
  return c
}
const sendsToMeta = () => metaCalls().filter((c) => c.path.endsWith('/messages'))

test('1-2: a successful marked send activates the marker for exactly 24h; a failed send and an unmarked flow do not', async ({ page }) => {
  await login(page, seed.emails.comm)
  setMode('ok')
  const before = sendsToMeta().length
  const ok = await startFlow(page, P.flowMarked, P.ok)
  expect(ok.status(), await ok.text()).toBe(201)
  await expect.poll(async () => (await marker(P.ok)) !== null, { timeout: 20_000 }).toBe(true)
  const m = await marker(P.ok)
  expect(m.account_id).toBe(seed.account)
  expect(Date.parse(m.expires_at) - Date.parse(m.sent_at)).toBe(DAY)
  expect(sendsToMeta().length).toBe(before + 1)

  // WhatsApp rejects the send: no marker may appear.
  setMode('reject')
  const failed = await startFlow(page, P.flowMarked, P.fail)
  expect(failed.status(), await failed.text()).toBeGreaterThanOrEqual(400)
  await page.waitForTimeout(3_000)
  expect(await marker(P.fail)).toBeNull()

  // Successful send from a flow WITHOUT the opt-in: no marker either.
  setMode('ok')
  const plain = await startFlow(page, P.flowPlain, P.plain)
  expect(plain.status(), await plain.text()).toBe(201)
  await page.waitForTimeout(3_000)
  expect(await marker(P.plain)).toBeNull()
  expect(blockedCalls()).toEqual([])
})

test('1b: all four payment nodes (S/ 20, 30, 40, 50) opt in; the thanks node and an equivalent node in another flow do not', async ({ page }) => {
  await login(page, seed.emails.comm)
  setMode('ok')
  const point = async (flow, node) => { await admin.from('flow_nodes').update({ config: { next_node_key: node } }).eq('flow_id', flow).eq('node_key', 'start') }
  const ordersBefore = JSON.stringify((await admin.from('order_confirmations').select('*').eq('account_id', seed.account).order('id')).data)
  // S/ 20 was already exercised by test 1 on chat "PP Uno"; run the other three amounts on their own chats.
  for (const [node, conv] of [['send_message_8', P.amt30], ['send_message_5', P.amt40], ['send_message_2', P.amt50]]) {
    await point(P.flowMarked, node)
    const r = await startFlow(page, P.flowMarked, conv)
    expect(r.status(), `${node}: ${await r.text()}`).toBe(201)
    await expect.poll(async () => (await marker(conv)) !== null, { timeout: 20_000, message: node }).toBe(true)
    const { count } = await admin.from('commercial_payment_pending').select('*', { count: 'exact', head: true }).eq('conversation_id', conv)
    expect(count).toBe(1)
  }
  // Same flow, a node that is not a payment instruction: no marker.
  await point(P.flowMarked, 'send_message_13')
  expect((await startFlow(page, P.flowMarked, P.thanks)).status()).toBe(201)
  await page.waitForTimeout(3_000)
  expect(await marker(P.thanks)).toBeNull()
  // Flag really lives only on the four nodes of the selected flow.
  const flagged = (await admin.from('flow_nodes').select('flow_id, node_key, config')).data.filter((n) => n.config && n.config.mark_payment_pending_24h === true)
  expect(flagged.map((n) => `${n.flow_id}:${n.node_key}`).sort()).toEqual(['send_message_12', 'send_message_2', 'send_message_5', 'send_message_8'].map((k) => `${P.flowMarked}:${k}`).sort())
  // Payments / orders untouched.
  expect(JSON.stringify((await admin.from('order_confirmations').select('*').eq('account_id', seed.account).order('id')).data)).toBe(ordersBefore)
  await point(P.flowMarked, 'send_message_12')
})

test('3,7: Comercial sees the row badge only on the pending conversation; the top yellow filter no longer exists', async ({ page }) => {
  await login(page, seed.emails.comm)
  await page.goto('/inbox')
  await expect(rowOf(page, 'PP Uno')).toContainText('Pago pendiente', { timeout: 30_000 })
  await expect(rowOf(page, 'PP Dos')).not.toContainText('Pago pendiente')
  await expect(rowOf(page, 'PP Tres')).not.toContainText('Pago pendiente')
  await expect(page.getByRole('button', { name: 'Pago pendiente', exact: true })).toHaveCount(0)
  await expect(rowOf(page, 'PP Uno')).toBeVisible()
  await expect(rowOf(page, 'PP Dos')).toBeVisible()
  await expect(rowOf(page, 'PP Tres')).toBeVisible()
})

test('4: Supervisor sees the badge', async ({ page }) => {
  await login(page, seed.emails.sup)
  await page.goto('/inbox')
  await expect(rowOf(page, 'PP Uno')).toContainText('Pago pendiente', { timeout: 30_000 })
  await expect(page.getByRole('button', { name: 'Pago pendiente', exact: true })).toHaveCount(0)
})

test('5: Logística can open the shared chat but sees no badge, no filter, and RLS returns nothing', async ({ page }) => {
  await login(page, seed.emails.logi)
  await page.goto('/inbox')
  await expect(rowOf(page, 'PP Uno')).toBeVisible({ timeout: 30_000 })
  await expect(rowOf(page, 'PP Uno')).not.toContainText('Pago pendiente')
  await expect(page.getByRole('button', { name: 'Pago pendiente', exact: true })).toHaveCount(0)
  const c = await asUser(seed.emails.logi)
  const { data, error } = await c.from('commercial_payment_pending').select('conversation_id')
  expect(error).toBeNull()
  expect(data).toEqual([])
})

test('6: another account cannot read the marker (even with the same operational role)', async () => {
  await admin.from('commercial_payment_pending').upsert({
    account_id: seed.outAccount, conversation_id: P.other, sent_at: new Date().toISOString(), expires_at: new Date(Date.now() + DAY).toISOString(),
  }, { onConflict: 'account_id,conversation_id' })
  const outsider = await asUser(seed.emails.out)
  const own = await outsider.from('commercial_payment_pending').select('conversation_id')
  expect(own.error).toBeNull()
  expect(own.data.map((r) => r.conversation_id)).toEqual([P.other])
  const comm = await asUser(seed.emails.comm)
  const mine = await comm.from('commercial_payment_pending').select('conversation_id')
  expect(mine.data.map((r) => r.conversation_id)).not.toContain(P.other)
  expect(mine.data.map((r) => r.conversation_id)).toContain(P.ok)
})

test('8,11: a customer reply does not clear the marker and an Inbox reload preserves it', async ({ page }) => {
  await admin.from('messages').insert({ conversation_id: P.ok, sender_type: 'customer', content_type: 'text', content_text: 'Ya pagué, gracias', status: 'delivered' })
  await login(page, seed.emails.comm)
  await page.goto('/inbox')
  await expect(rowOf(page, 'PP Uno')).toContainText('Pago pendiente', { timeout: 30_000 })
  await page.reload()
  await expect(rowOf(page, 'PP Uno')).toContainText('Pago pendiente', { timeout: 30_000 })
  expect(await marker(P.ok)).not.toBeNull()
})

test('9: a valid resend restarts the 24h window from the new send', async ({ page }) => {
  const old = new Date(Date.now() - 5 * 3600 * 1000)
  await admin.from('commercial_payment_pending').update({ sent_at: old.toISOString(), expires_at: new Date(old.getTime() + DAY).toISOString() }).eq('conversation_id', P.ok)
  await login(page, seed.emails.comm)
  setMode('ok')
  // The first run finished at its end node, so a new manual start is accepted.
  const again = await startFlow(page, P.flowMarked, P.ok)
  expect(again.status(), await again.text()).toBe(201)
  await expect.poll(async () => Date.parse((await marker(P.ok)).sent_at) > old.getTime() + 60_000, { timeout: 20_000 }).toBe(true)
  const m = await marker(P.ok)
  expect(Date.parse(m.expires_at) - Date.parse(m.sent_at)).toBe(DAY)
  expect(Date.parse(m.expires_at)).toBeGreaterThan(Date.now() + DAY - 120_000)
  const { count } = await admin.from('commercial_payment_pending').select('*', { count: 'exact', head: true }).eq('conversation_id', P.ok)
  expect(count).toBe(1)
})

test('10: the badge disappears exactly when the 24h expire (controlled browser time, strict boundary)', async ({ page }) => {
  // E = a moment 30 min ahead (keeps the Auth token valid under the fixed browser clock).
  const E = Date.now() + 30 * 60 * 1000
  const row = (conv, exp) => ({ account_id: seed.account, conversation_id: conv, sent_at: new Date(exp - DAY).toISOString(), expires_at: new Date(exp).toISOString() })
  await admin.from('commercial_payment_pending').upsert([row(P.edge, E), row(P.edgePlus, E + 1)], { onConflict: 'account_id,conversation_id' })
  await login(page, seed.emails.comm)
  await page.clock.setFixedTime(E - 1)
  await page.goto('/inbox')
  const edge = rowOf(page, 'PP Borde')
  const edgePlus = rowOf(page, 'PP Limite')
  // 1 ms before expiry: both still pending.
  await expect(edge).toContainText('Pago pendiente', { timeout: 30_000 })
  await expect(edgePlus).toContainText('Pago pendiente')
  // At expires_at exactly: the strict "greater than" hides the first, not the second.
  await page.clock.setFixedTime(E)
  await expect(edge).not.toContainText('Pago pendiente', { timeout: 15_000 })
  await expect(edgePlus).toContainText('Pago pendiente')
  // 1 ms later the second expires too; the flow-created marker (24h ahead of real now) is not affected by this clock.
  await page.clock.setFixedTime(E + 1)
  await expect(edgePlus).not.toContainText('Pago pendiente', { timeout: 15_000 })
  // Past expiry no row shows a stale badge (the top filter was removed; the chats themselves stay listed).
  await expect(page.getByRole('button', { name: 'Pago pendiente', exact: true })).toHaveCount(0)
  await expect(rowOf(page, 'PP Borde')).not.toContainText('Pago pendiente')
  await expect(rowOf(page, 'PP Limite')).not.toContainText('Pago pendiente')
})

test('12: browser users can never create, update or delete the marker directly', async () => {
  const snapshot = JSON.stringify((await admin.from('commercial_payment_pending').select('*').order('conversation_id')).data)
  for (const who of ['sup', 'comm', 'logi', 'out']) {
    const c = await asUser(seed.emails[who])
    const acct = who === 'out' ? seed.outAccount : seed.account
    const conv = who === 'out' ? P.other : P.fail
    const ins = await c.from('commercial_payment_pending').insert({ account_id: acct, conversation_id: conv, sent_at: new Date().toISOString(), expires_at: new Date(Date.now() + DAY).toISOString() })
    expect(ins.error?.code, `${who} insert`).toBe('42501')
    const upd = await c.from('commercial_payment_pending').update({ expires_at: new Date(Date.now() + 10 * DAY).toISOString() }).eq('conversation_id', P.ok)
    expect(upd.error?.code, `${who} update`).toBe('42501')
    const del = await c.from('commercial_payment_pending').delete().eq('conversation_id', P.ok)
    expect(del.error?.code, `${who} delete`).toBe('42501')
  }
  expect(JSON.stringify((await admin.from('commercial_payment_pending').select('*').order('conversation_id')).data)).toBe(snapshot)
  expect(blockedCalls()).toEqual([])
})
