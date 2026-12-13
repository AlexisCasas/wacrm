// Test process preload only. No real Graph requests, even on an unexpected payload.
const { appendFileSync } = require('node:fs')
const { randomUUID } = require('node:crypto')
if (process.env.TPL_IMG_QA !== '1' || process.env.NEXT_PUBLIC_SUPABASE_URL !== 'https://127.0.0.1:54329') throw new Error('refusing mock outside disposable QA')
const realFetch = globalThis.fetch
globalThis.fetch = async (input, init) => {
  const url = new URL(typeof input === 'string' || input instanceof URL ? input : input.url)
  if (url.hostname === 'graph.facebook.com') {
    if (init?.method !== 'POST' || !/\/990000000001\/messages$/.test(url.pathname) || new Headers(init.headers).get('authorization') !== 'Bearer qa-template-photo-token') {
      throw new Error('unexpected Graph request blocked')
    }
    const body = JSON.parse(init.body)
    if (body.type !== 'template') throw new Error('unexpected message type blocked')
    const name = body.template?.name
    const link = body.template?.components?.find(c => c.type === 'header')?.parameters?.[0]?.image?.link
    if (name === 'foto_derivacion_pedido') {
      if (typeof link !== 'string' || !link.startsWith('https://127.0.0.1:54329/storage/v1/object/public/chat-media/account-') || !link.includes('/template-headers/')) throw new Error('wrong synthetic image link')
      const response = await realFetch(link)
      if (!response.ok || !response.headers.get('content-type')?.startsWith('image/')) throw new Error('synthetic image is not accessible')
      await response.arrayBuffer()
    } else if (name !== 'qa_solo_texto' || link) throw new Error('unexpected template')
    const id = 'wamid.qa.' + randomUUID()
    appendFileSync(process.env.TPL_IMG_QA_LOG, JSON.stringify({ id, name, link: link ?? null }) + '\n')
    return Response.json({ messaging_product: 'whatsapp', messages: [{ id }] })
  }
  if (!['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname)) throw new Error('external fetch blocked by synthetic QA')
  return realFetch(input, init)
}
