import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { isUuid } from '@/lib/orders/logistics/files'
import { authorize, readJsonObject, respond } from '@/lib/orders/logistics/http'
import { activateReplacementCandidate } from '@/lib/orders/logistics/voucher-replacement-activation'
import { authorizeReplacementDestination, authorizeReplacementRecipient } from '@/lib/orders/logistics/voucher-replacement-destination'
import { reviewReplacementCandidate, withdrawReplacementCandidate } from '@/lib/orders/logistics/voucher-replacement-review'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

/** VR-05: three OFF-by-default write gates; no Meta side effects. */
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
    if(body.action==='authorize_destination'){
      if(process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_ACTIVATE_ENABLED!=='true'||
         process.env.WACRM_SHALOM_VOUCHER_DESTINATION_CHANGE_ENABLED!=='true'){
        return NextResponse.json({error:'destination_change_disabled'},{status:404})
      }
      return respond(await authorizeReplacementDestination(auth.ctx,admin,{
        orderId,candidateId,candidateVersion:body.candidate_version,
        logisticsVersion:body.logistics_version,shipmentVersion:body.shipment_version,
        reason:body.reason,customerConfirmed:body.customer_confirmed,
      }))
    }
    if(body.action==='authorize_recipient'){
      if(process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_ACTIVATE_ENABLED!=='true'){
        return NextResponse.json({error:'activation_disabled'},{status:404})
      }
      return respond(await authorizeReplacementRecipient(auth.ctx,admin,{
        orderId,candidateId,candidateVersion:body.candidate_version,
        logisticsVersion:body.logistics_version,shipmentVersion:body.shipment_version,
        reason:body.reason,customerConfirmed:body.customer_confirmed,
      }))
    }
    if(body.action==='activate'){
      if(process.env.WACRM_SHALOM_VOUCHER_REPLACEMENT_ACTIVATE_ENABLED!=='true'){
        return NextResponse.json({error:'activation_disabled'},{status:404})
      }
      return respond(await activateReplacementCandidate(auth.ctx,admin,{
        orderId,candidateId,candidateVersion:body.candidate_version,
        logisticsVersion:body.logistics_version,shipmentVersion:body.shipment_version,
      }))
    }
    if(body.action==='review'){
      return respond(await reviewReplacementCandidate(auth.ctx,admin,{
        orderId,candidateId,number:body.number,code:body.code,destination:body.destination,dni:body.dni,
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
