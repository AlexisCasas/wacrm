import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { isUuid } from '@/lib/orders/logistics/files'
import { authorize, readJsonObject, respond } from '@/lib/orders/logistics/http'
import { reviewReplacementCandidate, withdrawReplacementCandidate } from '@/lib/orders/logistics/voucher-replacement-review'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

/** SHALOM-VR-03: review/withdraw only, never activate V2 or send to Meta. */
export async function POST(request: Request, {params}:{params:Promise<{orderId:string;candidateId:string}>}) {
  try {
    if(process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW!=='true'||
       process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_WRITE_ENABLED!=='true'){
      return NextResponse.json({error:'feature_disabled'},{status:404})
    }
    if(request.headers.get('sec-fetch-site')==='cross-site'){
      return NextResponse.json({error:'forbidden'},{status:403})
    }
    const auth=await authorize()
    if(!auth.ok)return auth.response
    const {orderId,candidateId}=await params
    if(!isUuid(orderId)||!isUuid(candidateId))return NextResponse.json({error:'invalid_id'},{status:400})
    const limit=checkRateLimit('voucher-replacement-review:'+auth.ctx.accountId+':'+auth.ctx.userId,{limit:15,windowMs:60_000})
    if(!limit.success)return rateLimitResponse(limit) as NextResponse
    const body=await readJsonObject(request)
    if(!body)return NextResponse.json({error:'invalid_request'},{status:400})
    const admin=supabaseAdmin()
    if(body.action==='review'){
      return respond(await reviewReplacementCandidate(auth.ctx,admin,{
        orderId,candidateId,number:body.number,code:body.code,destination:body.destination,
        expectedVersion:body.expected_version,
      }))
    }
    if(body.action==='withdraw'){
      return respond(await withdrawReplacementCandidate(auth.ctx,admin,{
        orderId,candidateId,expectedVersion:body.expected_version,
      }))
    }
    return NextResponse.json({error:'invalid_action'},{status:400})
  }catch(error){return toErrorResponse(error)}
}
