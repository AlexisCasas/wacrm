// Test process preload only: no real Graph request is possible. The next answer is chosen by the spec through PKN_QA_MODE (one shot).
const { appendFileSync, existsSync, readFileSync, rmSync } = require('node:fs')
const { randomUUID } = require('node:crypto')
const path = require('node:path')
const { metaStatus, sql } = require(path.join(__dirname, 'webhook.cjs'))
if (process.env.PKN_QA !== '1' || process.env.NEXT_PUBLIC_SUPABASE_URL !== 'https://127.0.0.1:54329') throw new Error('refusing mock outside disposable QA')
const realFetch = globalThis.fetch
globalThis.fetch = async (input, init) => {
  const url = new URL(typeof input === 'string' || input instanceof URL ? input : input.url)
  if (url.hostname !== 'graph.facebook.com') {
    if (!['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname)) throw new Error('external fetch blocked by synthetic QA')
    return realFetch(input, init)
  }
  if (init?.method !== 'POST' || !/\/990000000001\/messages$/.test(url.pathname) || new Headers(init.headers).get('authorization') !== 'Bearer qa-packaging-token') {
    throw new Error('unexpected Graph request blocked')
  }
  const body = JSON.parse(init.body)
  // Only the photo: a plain image with no caption and no template.
  if (body.type !== 'image' || body.template || Object.keys(body.image ?? {}).join() !== 'link') throw new Error('unexpected message: ' + JSON.stringify(Object.keys(body)))
  const link = body.image.link
  if (!link.startsWith('https://127.0.0.1:54329/storage/v1/object/sign/order-docs/account-')) throw new Error('wrong synthetic image link')
  const image = await realFetch(link)
  if (!image.ok || !image.headers.get('content-type')?.startsWith('image/')) throw new Error('synthetic image is not accessible')
  await image.arrayBuffer()

  const file = process.env.PKN_QA_MODE
  const mode = existsSync(file) ? readFileSync(file, 'utf8').trim() : 'ok'
  rmSync(file, { force: true })
  const id = 'wamid.qa.' + randomUUID()
  const log = (extra = {}) => appendFileSync(process.env.PKN_QA_LOG, JSON.stringify({ id, mode, type: body.type, ...extra }) + '\n')
  if (mode === 'reject') { log(); return Response.json({ error: { message: 'QA synthetic rejection', code: 100 } }, { status: 400 }) }
  if (mode === 'window') { log(); return Response.json({ error: { message: '(#131047) Re-engagement message', code: 131047 } }, { status: 400 }) }
  if (mode === 'network') { log(); throw new TypeError('fetch failed') }
  if (mode === 'early_fail') {
    // Meta's `failed` is received AND processed before this answer exists, so before the app can save the message.
    await metaStatus(id, 'failed', realFetch)
    log({ savedWhenFailed: Number(sql(`select count(*) from public.messages where message_id = '${id}'`)) })
  } else log()
  return Response.json({ messaging_product: 'whatsapp', messages: [{ id }] })
}
