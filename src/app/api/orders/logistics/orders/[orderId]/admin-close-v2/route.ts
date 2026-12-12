import { NextResponse } from 'next/server'
import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, readJsonObject } from '@/lib/orders/logistics/http'
import { denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { isUuid } from '@/lib/orders/logistics/files'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'
import { parseCloseIntent, isSnapshot, isGeneration, parseReopenIntent } from '@/lib/orders/fin05/contract'

// Candidate ONLY. Never expose on the VPS or a hosted database.
// FIN-08 must replace this gate and disable the legacy unpaid-close POST atomically.
const enabled = () => process.env.FIN05_CANDIDATE_QA === 'true' &&
  process.env.LOCAL_URL === 'http://127.0.0.1:55321' &&
  process.env.NEXT_PUBLIC_SUPABASE_URL === process.env.LOCAL_URL
const reply = (body: object, status = 200) => NextResponse.json(body, { status, headers: { 'Cache-Control': 'no-store' } })
type Params = { params: Promise<{ orderId: string }> }
async function preflight(orderId: string) {
  const auth = await authorize()
  if (!auth.ok) return { response: auth.response } as const
  if (!isUuid(orderId)) return { response: reply({ error: 'invalid_order_id' }, 400) } as const
  const denied = await denyUnlessLogisticsInDatabase(auth.ctx)
  if (denied) return { response: reply({ error: denied.error }, denied.status) } as const
  const found = await auth.ctx.supabase.from('order_confirmations').select('id')
    .eq('account_id', auth.ctx.accountId).eq('id', orderId).maybeSingle()
  if (found.error) return { response: reply({ error: 'admin_close_unavailable' }, 503) } as const
  if (!found.data) return { response: reply({ error: 'not_found' }, 404) } as const
  return { ctx: auth.ctx } as const
}
const rpcError = (code: string | undefined) => {
  if (code === '42501') return reply({ error: 'not_authorized' }, 403)
  if (code === '40001' || code === '40P01') return reply({ error: 'concurrent_retry' }, 409)
  console.error('[fin05] closure RPC failed', code)
  return reply({ error: 'admin_close_unavailable' }, 503)
}
export async function GET(_request: Request, { params }: Params) {
  if (!enabled()) return reply({ error: 'not_found' }, 404)
  try {
    const { orderId } = await params
    const auth = await preflight(orderId)
    if (auth.response) return auth.response
    const { data, error } = await supabaseAdmin().rpc('fin02_close_snapshot', {
      p_account: auth.ctx.accountId, p_actor: auth.ctx.userId, p_order: orderId,
    })
    if (error) return rpcError(error.code)
    if (data?.ok === false && typeof data.reason === 'string') {
      const closed=data.reason==='already_closed'
      let canReopen=false
      if(closed && process.env.FIN06_CANDIDATE_QA==='true' && isGeneration(data.generation)){
        const role=await auth.ctx.supabase.from('profiles').select('operational_role').eq('account_id',auth.ctx.accountId).eq('user_id',auth.ctx.userId).maybeSingle()
        if(role.error)return reply({error:'admin_close_unavailable'},503)
        canReopen=role.data?.operational_role==='supervisor'
      }
      return reply({ closed, can_close: false, reason: data.reason, can_reopen:canReopen, generation:data.generation })
    }
    if (!isSnapshot(data)) return reply({ error: 'admin_close_unavailable' }, 503)
    return reply({ closed: false, can_close: true, snapshot: data })
  } catch (error) { return toErrorResponse(error) }
}
export async function POST(request: Request, { params }: Params) {
  if (!enabled()) return reply({ error: 'not_found' }, 404)
  try {
    const { orderId } = await params
    const auth = await preflight(orderId)
    if (auth.response) return auth.response
    // The isolated browser always runs at this exact origin. Next can normalize
    // request.url to localhost even when the browser addressed 127.0.0.1.
    // Never derive a trusted origin from the incoming Host/forwarded headers.
    // FIN-08 must use the configured canonical public origin for production.
    if (request.headers.get('origin') !== 'http://127.0.0.1:3100' ||
        request.headers.get('sec-fetch-site') === 'cross-site') return reply({ error: 'invalid_origin' }, 403)
    if (!request.headers.get('content-type')?.toLowerCase().startsWith('application/json')) return reply({ error: 'invalid_request' }, 415)
    const rate = checkRateLimit(`order-admin-close-v2:${auth.ctx.accountId}:${auth.ctx.userId}`, { limit: 10, windowMs: 60_000 })
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    const intent = parseCloseIntent(await readJsonObject(request))
    if (!intent || (process.env.FIN06_CANDIDATE_QA==='true' && !isGeneration(intent.generation))) return reply({ error: 'invalid_request' }, 400)
    const { data, error } = await supabaseAdmin().rpc('fin02_close_with_payment', {
      p_account: auth.ctx.accountId, p_actor: auth.ctx.userId, p_order: orderId,
      p_request: intent.request_key, p_expected_total: intent.total, p_expected_paid: intent.paid,
      p_expected_version: intent.version, p_confirm_collected: intent.confirm_collected,
      p_declared_paid_at: intent.declared_paid_at,
      ...(isGeneration(intent.generation)?{p_expected_generation:intent.generation}:{}),
    })
    if (error) return rpcError(error.code)
    if (data?.ok !== true) return reply({ error: typeof data?.reason === 'string' ? data.reason : 'rejected' }, 409)
    if (data.balance !== '0.00' || typeof data.changed !== 'boolean') return reply({ error: 'admin_close_unavailable' }, 503)
    return reply({ closed: true, changed: data.changed, replayed: data.replayed === true, routing: data.routing,
      amount_registered: data.amount_registered, balance: data.balance })
  } catch (error) { return toErrorResponse(error) }
}

export async function PATCH(request:Request,{params}:Params){
 if(!enabled()||process.env.FIN06_CANDIDATE_QA!=='true')return reply({error:'not_found'},404)
 try{
  const {orderId}=await params
  const auth=await preflight(orderId)
  if(auth.response)return auth.response
  if(request.headers.get('origin')!=='http://127.0.0.1:3100'||request.headers.get('sec-fetch-site')==='cross-site')return reply({error:'invalid_origin'},403)
  if(!request.headers.get('content-type')?.toLowerCase().startsWith('application/json'))return reply({error:'invalid_request'},415)
  const rate=checkRateLimit(`order-reopen-v2:${auth.ctx.accountId}:${auth.ctx.userId}`,{limit:10,windowMs:60000})
  if(!rate.success)return rateLimitResponse(rate) as NextResponse
  const intent=parseReopenIntent(await readJsonObject(request))
  if(!intent)return reply({error:'reason_required'},400)
  const {data,error}=await supabaseAdmin().rpc('fin06_reopen',{p_account:auth.ctx.accountId,p_actor:auth.ctx.userId,p_order:orderId,p_request:intent.request_key,p_expected_generation:intent.generation,p_reason:intent.reason})
  if(error)return rpcError(error.code)
  if(data?.ok!==true)return reply({error:typeof data?.reason==='string'?data.reason:'rejected'},409)
  return reply({reopened:true,changed:data.changed===true,generation:data.generation,routing:data.routing,tracking:data.tracking})
 }catch(error){return toErrorResponse(error)}
}
