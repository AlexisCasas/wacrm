// @vitest-environment node
/**
 * OLVA-RESOLUTION-01 (Mejora 2) · REAL local stack (disposable Supabase) + the REAL receipt-send service and ledger RPCs.
 * Only the WhatsApp transport is simulated (an injected sender: no Meta, no real number, no real WhatsApp). Synthetic data only.
 * Covers: PDF and image receipts, success, definitive rejection, timeout -> uncertain, Meta accepted-but-not-saved, orphan `sending`,
 * double click / concurrency, retries, late provider answers, Supervisor-only resolution and "never resend automatically".
 * Skipped unless LOCAL_URL is set. LOCAL ONLY (see test-support/qa-env).
 */
import { randomBytes } from 'node:crypto'

import { afterAll, beforeAll, describe, expect, it } from 'vitest'

import { sendManualCarrierReceipt } from '@/lib/orders/manual-carrier-receipt-send'
import { SendMessageError, type SendMessageParams, type SendMessageResult } from '@/lib/whatsapp/send-message'
import { createWorld, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'

const BUCKET = 'order-docs'
type Mode = 'ok' | 'rejected' | 'timeout' | 'persist_failed'

let w: QaWorld
let n = 0
let mode: Mode = 'ok'
const sends: SendMessageParams[] = []
const key = (p: string) => `${w.tag}-${p}-${(n += 1)}`

/** Simulated WhatsApp transport + persistence (what sendMessageToConversation does against Meta and the database). */
const fakeSend = async (_db: unknown, _account: string, params: SendMessageParams): Promise<SendMessageResult> => {
  sends.push(params)
  if (mode === 'rejected') throw new SendMessageError('invalid_params', 'Meta rejected the media', 400)
  if (mode === 'timeout') throw new SendMessageError('meta_error', 'request timed out', 502)
  if (mode === 'persist_failed') throw new SendMessageError('db_error', 'Message sent to Meta but failed to save to DB: boom', 500)
  const wamid = `wamid.QA${randomBytes(8).toString('hex')}`
  const { data, error } = await w.admin.from('messages').insert({
    conversation_id: params.conversationId, sender_type: 'agent', content_type: params.messageType,
    content_text: 'synthetic receipt', message_id: wamid, status: 'sent',
  }).select('id').single()
  if (error) throw error
  return { messageId: (data as { id: string }).id, whatsappMessageId: wamid } as unknown as SendMessageResult
}

interface Prepared { order: string; conv: string; doc: string; mime: string }

async function prepare(label: string, mime = 'application/pdf'): Promise<Prepared> {
  const { data: contact } = await w.admin.from('contacts').insert({ user_id: w.owner.id, account_id: w.acc, phone: `51900${Math.floor(100000 + Math.random() * 899999)}`, name: `QA ${label}` }).select('id').single()
  const { data: conv } = await w.admin.from('conversations').insert({ user_id: w.owner.id, account_id: w.acc, contact_id: (contact as { id: string }).id }).select('id').single()
  const convId = (conv as { id: string }).id
  await w.admin.from('conversation_routing').insert({ conversation_id: convId, account_id: w.acc, stage: 'logistics', version: 1 })
  const order = await w.mkOrder(w.acc, key('order'), { conversation_id: convId })
  const cfg = await w.admin.rpc('configure_order_tracking_mode', { p_account: w.acc, p_actor: w.logi.id, p_order: order, p_mode: 'manual', p_manual_agency_name: 'Olva QA' })
  if (cfg.error) throw cfg.error
  const doc = crypto.randomUUID()
  const ext = mime === 'application/pdf' ? 'pdf' : mime.split('/')[1]
  const path = `account-${w.acc}/orders/${order}/manual-carrier/${doc}.${ext}`
  const bytes = mime === 'application/pdf' ? new TextEncoder().encode(`%PDF-1.7\n% ${randomBytes(8).toString('hex')}\n`)
    : Uint8Array.from([0xff, 0xd8, 0xff, 0xe0, ...randomBytes(8), 0xff, 0xd9])
  const up = await w.admin.storage.from(BUCKET).upload(path, bytes, { contentType: mime, upsert: true })
  if (up.error) throw up.error
  w.track(path)
  const reg = await w.admin.rpc('register_manual_carrier_document', {
    p_account: w.acc, p_actor: w.logi.id, p_order: order, p_doc_id: doc, p_request_key: key('reg'), p_storage_path: path,
    p_filename: `boleta.${ext}`, p_mime: mime, p_size: bytes.length, p_hash: randomBytes(32).toString('hex'),
  })
  if (reg.error) throw reg.error
  return { order, conv: convId, doc, mime }
}

const send = (p: Prepared, k: string) => sendManualCarrierReceipt(w.ctxOf(w.logi, w.acc), w.admin, p.order, p.doc, k, fakeSend)
const dispatches = async (p: Prepared) =>
  ((await w.admin.from('order_manual_carrier_receipt_dispatches').select('*').eq('document_id', p.doc).order('claimed_at')).data ?? []) as Array<Record<string, unknown>>
const age = async (id: string, minutes: number) => {
  const { data } = await w.admin.from('order_manual_carrier_receipt_dispatches').select('claimed_at,sending_at,finished_at').eq('id', id).single()
  const row = data as { claimed_at: string; sending_at: string | null; finished_at: string | null }
  const shift = (v: string | null) => (v ? new Date(new Date(v).getTime() - minutes * 60_000).toISOString() : null)
  const { error } = await w.admin.from('order_manual_carrier_receipt_dispatches')
    .update({ claimed_at: shift(row.claimed_at), sending_at: shift(row.sending_at), finished_at: shift(row.finished_at) }).eq('id', id)
  if (error) throw error
}
const resolve = (p: Prepared, id: string, resolution: string, reason: string, wamid?: string, actor = w.sup.id) =>
  w.admin.rpc('resolve_manual_carrier_receipt_send', { p_account: w.acc, p_actor: actor, p_order: p.order, p_dispatch: id, p_resolution: resolution, p_reason: reason, ...(wamid ? { p_wamid: wamid } : {}) })

describe.skipIf(!QA_ENABLED)('Supervisor resolution of uncertain receipt sends (local stack, simulated WhatsApp)', () => {
  beforeAll(async () => { w = await createWorld(BUCKET) }, 120_000)
  afterAll(async () => { if (w) await w.dispose() }, 120_000)

  it('sends PDF as a document and JPEG as an image; each exactly once; a replay does not send again', async () => {
    mode = 'ok'
    const before = sends.length
    const pdf = await prepare('pdf')
    const k = key('pdf')
    const first = await send(pdf, k)
    expect(first.ok).toBe(true)
    const replay = await send(pdf, k)
    expect(replay.ok).toBe(true)
    expect(sends.length).toBe(before + 1)
    expect(sends.at(-1)).toMatchObject({ messageType: 'document', filename: 'boleta.pdf', conversationId: pdf.conv })
    const img = await prepare('img', 'image/jpeg')
    expect((await send(img, key('img'))).ok).toBe(true)
    expect(sends.at(-1)).toMatchObject({ messageType: 'image', conversationId: img.conv })
    expect((await dispatches(pdf)).map((d) => d.status)).toEqual(['sent'])
  })

  it('a definitive rejection is `failed` (nothing left) and the same key may retry', async () => {
    const p = await prepare('rejected')
    mode = 'rejected'
    const k = key('rej')
    const res = await send(p, k)
    expect(res).toMatchObject({ ok: false, status: 502 })
    expect((await dispatches(p))[0]).toMatchObject({ status: 'failed' })
    mode = 'ok'
    expect((await send(p, k)).ok).toBe(true)
  })

  it('a timeout is `uncertain`: no automatic resend, retries and new keys are refused, even concurrently', async () => {
    const p = await prepare('timeout')
    mode = 'timeout'
    const before = sends.length
    const k = key('to')
    expect(await send(p, k)).toMatchObject({ ok: false, status: 409 })
    expect((await dispatches(p))[0]).toMatchObject({ status: 'uncertain', error_code: 'meta_unreachable' })
    mode = 'ok'
    const attempts = await Promise.all([send(p, k), send(p, k), send(p, key('again')), send(p, key('again2'))])
    expect(attempts.every((a) => !a.ok && a.status === 409)).toBe(true)
    expect(sends.length).toBe(before + 1)
    expect(await dispatches(p)).toHaveLength(1)
  })

  it('Supervisor-only: logistics, commercial, viewer and a Supervisor of another account are refused and nothing changes', async () => {
    const p = await prepare('perm')
    mode = 'timeout'
    await send(p, key('perm'))
    const id = (await dispatches(p))[0].id as string
    await age(id, 20)
    for (const actor of [w.logi.id, w.comm.id, w.viewer.id, w.foreign.id, w.owner.id]) {
      const r = await resolve(p, id, 'confirmed_not_sent', 'Verificado sin rastro', undefined, actor)
      expect(r.error?.code, actor).toBe('42501')
      expect((await w.admin.rpc('manual_receipt_resolution_review', { p_account: w.acc, p_actor: actor, p_order: p.order, p_document: p.doc })).error?.code).toBe('42501')
    }
    expect((await dispatches(p))[0].status).toBe('uncertain')
    const review = await w.admin.rpc('manual_receipt_resolution_review', { p_account: w.acc, p_actor: w.sup.id, p_order: p.order, p_document: p.doc })
    expect(review.error).toBeNull()
    expect((review.data as { dispatches: Array<{ can_resolve: boolean }> }).dispatches[0].can_resolve).toBe(true)
  })

  it('"not sent" needs the reason, the wait and no trace; then a NEW send is possible only by a person (new key)', async () => {
    const p = await prepare('notsent')
    mode = 'timeout'
    await send(p, key('ns'))
    const id = (await dispatches(p))[0].id as string
    expect((await resolve(p, id, 'confirmed_not_sent', 'corto')).data).toMatchObject({ ok: false, reason: 'reason_required' })
    expect((await resolve(p, id, 'confirmed_not_sent', 'Verificado en la conversacion')).data).toMatchObject({ ok: false, reason: 'too_recent' })
    await age(id, 20)
    const done = await resolve(p, id, 'confirmed_not_sent', 'Verificado en la conversacion')
    expect(done.data).toMatchObject({ ok: true, changed: true, status: 'failed', evidence_level: 'no_trace' })
    expect((await dispatches(p))[0]).toMatchObject({ status: 'failed', resolution: 'confirmed_not_sent', resolved_by: w.sup.id })
    // the late provider answer cannot revive a resolved dispatch
    const late = await w.admin.rpc('finish_manual_carrier_receipt_send', { p_account: w.acc, p_actor: w.logi.id, p_dispatch: id, p_outcome: 'sent', p_wamid: 'wamid.LATE0000001', p_message_id: null, p_error_code: null })
    expect((late.data as { ok: boolean }).ok).toBe(false)
    expect((await dispatches(p))[0].status).toBe('failed')
    const before = sends.length
    mode = 'ok'
    expect((await send(p, key('retry'))).ok).toBe(true)
    expect(sends.length).toBe(before + 1)
  })

  it('double click / concurrent resolution: exactly one change and one audit event', async () => {
    const p = await prepare('dbl')
    mode = 'timeout'
    await send(p, key('dbl'))
    const id = (await dispatches(p))[0].id as string
    await age(id, 20)
    const results = await Promise.all(Array.from({ length: 6 }, () => resolve(p, id, 'confirmed_not_sent', 'Verificado en la conversacion')))
    const changed = results.filter((r) => (r.data as { changed?: boolean }).changed === true)
    expect(changed).toHaveLength(1)
    expect(results.every((r) => (r.data as { ok: boolean }).ok)).toBe(true)
    const events = await w.admin.from('order_manual_carrier_receipt_resolution_events').select('id').eq('dispatch_id', id)
    expect(events.data).toHaveLength(1)
    // concurrent contradictory resolutions: only one wins, the other is refused
    const q = await prepare('race')
    mode = 'persist_failed'
    await send(q, key('race'))
    const qid = (await dispatches(q))[0].id as string
    await age(qid, 20)
    const race = await Promise.all([
      resolve(q, qid, 'confirmed_sent', 'Meta acepto, verificado', 'wamid.RACEWINNER0001'),
      resolve(q, qid, 'confirmed_not_sent', 'Verificado sin rastro'),
    ])
    const oks = race.filter((r) => (r.data as { ok: boolean }).ok)
    expect(oks).toHaveLength(1)
    expect((await dispatches(q))[0].status).toBe((oks[0].data as { status: string }).status)
  })

  it('Meta accepted but the message was not saved: "sent" is allowed only with the provider wamid, "not sent" is refused', async () => {
    const p = await prepare('persist')
    mode = 'persist_failed'
    await send(p, key('persist'))
    const id = (await dispatches(p))[0].id as string
    expect((await dispatches(p))[0]).toMatchObject({ status: 'uncertain', error_code: 'persist_failed' })
    await age(id, 20)
    expect((await resolve(p, id, 'confirmed_not_sent', 'Verificado sin rastro')).data).toMatchObject({ ok: false, reason: 'evidence_contradicts', detail: 'provider_accepted' })
    expect((await resolve(p, id, 'confirmed_sent', 'Meta acepto, verificado', 'no-es-un-wamid')).data).toMatchObject({ ok: false, reason: 'evidence_insufficient' })
    const ok = await resolve(p, id, 'confirmed_sent', 'Meta acepto, verificado', 'wamid.PROVIDERQA0001')
    expect(ok.data).toMatchObject({ ok: true, status: 'sent', evidence_level: 'provider_reported' })
  })

  it('a persisted outbound message of the conversation verifies "sent" and blocks "not sent"; an unrelated wamid is refused', async () => {
    const p = await prepare('verified', 'image/png')
    mode = 'timeout'
    await send(p, key('ver'))
    const id = (await dispatches(p))[0].id as string
    const wamid = `wamid.QAVERIFIED${randomBytes(4).toString('hex')}`
    const msg = await w.admin.from('messages').insert({ conversation_id: p.conv, sender_type: 'agent', content_type: 'image', content_text: 'synthetic', message_id: wamid, status: 'sent' }).select('id').single()
    expect(msg.error).toBeNull()
    await age(id, 20)
    expect((await resolve(p, id, 'confirmed_not_sent', 'Verificado sin rastro')).data).toMatchObject({ ok: false, reason: 'evidence_contradicts', detail: 'message_found' })
    expect((await resolve(p, id, 'confirmed_sent', 'Visto en la conversacion', 'wamid.NOTTHISONE0001')).data).toMatchObject({ ok: false, reason: 'evidence_insufficient' })
    const ok = await resolve(p, id, 'confirmed_sent', 'Visto en la conversacion', wamid)
    expect(ok.data).toMatchObject({ ok: true, status: 'sent', evidence_level: 'verified' })
    expect((await dispatches(p))[0]).toMatchObject({ status: 'sent', wamid, message_row_id: (msg.data as { id: string }).id })
    // a second send of an already sent receipt is refused
    mode = 'ok'
    const before = sends.length
    expect((await send(p, key('twice'))).ok).toBe(false)
    expect(sends.length).toBe(before)
  })

  it('orphan `sending` (process died): flagged by a Supervisor, then resolved; nothing is resent', async () => {
    const p = await prepare('orphan')
    const claim = await w.admin.rpc('claim_manual_carrier_receipt_send', { p_account: w.acc, p_actor: w.logi.id, p_order: p.order, p_document: p.doc, p_key: key('orphan') })
    const id = (claim.data as { dispatch_id: string }).dispatch_id
    await w.admin.rpc('mark_manual_carrier_receipt_sending', { p_account: w.acc, p_actor: w.logi.id, p_dispatch: id })
    const before = sends.length
    const flagReq = (actor: string) => w.admin.rpc('flag_stale_manual_receipt_for_review', { p_account: w.acc, p_actor: actor, p_order: p.order, p_dispatch: id, p_reason: 'Proceso interrumpido sin respuesta' })
    expect((await flagReq(w.sup.id)).data).toMatchObject({ ok: false, reason: 'not_stale' })
    expect((await flagReq(w.logi.id)).error?.code).toBe('42501')
    await w.admin.from('order_manual_carrier_receipt_dispatches').update({ claimed_at: new Date(Date.now() - 8 * 60_000).toISOString(), sending_at: new Date(Date.now() - 7 * 60_000).toISOString() }).eq('id', id)
    expect((await flagReq(w.sup.id)).data).toMatchObject({ ok: true, changed: true, status: 'uncertain' })
    expect((await flagReq(w.sup.id)).data).toMatchObject({ ok: true, changed: false })
    expect((await dispatches(p))[0]).toMatchObject({ status: 'uncertain', error_code: 'interrupted_send' })
    // while it is open nothing can be sent for this receipt
    mode = 'ok'
    expect((await send(p, key('blocked'))).ok).toBe(false)
    await age(id, 20)
    expect((await resolve(p, id, 'confirmed_not_sent', 'Interrumpido, no salio nada')).data).toMatchObject({ ok: true, status: 'failed' })
    expect(sends.length).toBe(before)
  })

  it('an abandoned claim is cancelled by a Supervisor only after 5 minutes', async () => {
    const p = await prepare('claim')
    const claim = await w.admin.rpc('claim_manual_carrier_receipt_send', { p_account: w.acc, p_actor: w.logi.id, p_order: p.order, p_document: p.doc, p_key: key('claim') })
    const id = (claim.data as { dispatch_id: string }).dispatch_id
    const cancel = (actor: string) => w.admin.rpc('cancel_abandoned_manual_receipt_claim', { p_account: w.acc, p_actor: actor, p_order: p.order, p_dispatch: id, p_reason: 'Reserva abandonada, nada salio' })
    expect((await cancel(w.sup.id)).data).toMatchObject({ ok: false, reason: 'not_stale' })
    await age(id, 6)
    expect((await cancel(w.logi.id)).error?.code).toBe('42501')
    expect((await cancel(w.sup.id)).data).toMatchObject({ ok: true, changed: true, status: 'failed' })
    expect((await cancel(w.sup.id)).data).toMatchObject({ ok: true, changed: false })
  })

  it('a correctly sent receipt cannot be touched by any resolution function', async () => {
    mode = 'ok'
    const p = await prepare('sent')
    expect((await send(p, key('sent'))).ok).toBe(true)
    const row = (await dispatches(p))[0]
    const id = row.id as string
    await age(id, 30)
    expect((await resolve(p, id, 'confirmed_not_sent', 'Motivo suficiente')).data).toMatchObject({ ok: false, reason: 'not_uncertain' })
    expect((await w.admin.rpc('flag_stale_manual_receipt_for_review', { p_account: w.acc, p_actor: w.sup.id, p_order: p.order, p_dispatch: id, p_reason: 'Motivo suficiente' })).data).toMatchObject({ ok: false, reason: 'not_sending' })
    expect((await w.admin.rpc('cancel_abandoned_manual_receipt_claim', { p_account: w.acc, p_actor: w.sup.id, p_order: p.order, p_dispatch: id, p_reason: 'Motivo suficiente' })).data).toMatchObject({ ok: false, reason: 'not_claimed' })
    const after = (await dispatches(p))[0]
    expect({ status: after.status, wamid: after.wamid, resolution: after.resolution }).toEqual({ status: 'sent', wamid: row.wamid, resolution: null })
  })
})
