import type { SupabaseClient } from '@supabase/supabase-js'

import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { ORDER_DOCS_BUCKET } from '@/lib/orders/logistics/constants'
import { fail, mapRpcError, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid, sha256Hex, sniffMime } from '@/lib/orders/logistics/files'

type Caller = Pick<LogisticsCaller, 'userId' | 'accountId'>

export interface ActivateReplacementInput {
  orderId: unknown
  candidateId: unknown
  candidateVersion: unknown
  logisticsVersion: unknown
  shipmentVersion: unknown
}

export interface ActivatedReplacement {
  activated: true
  changed: boolean
  document_id: string
  logistics_version: number
  identifier_version: number | null
  guide_changed: boolean
  destination_changed: boolean
  recipient_changed: boolean
  notice_pending: boolean
}

const safeVersion = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v >= 1

/**
 * A missing/mutated storage object must never become the current voucher.
 * The SQL RPC is independently gated, serialized and checks every state again.
 * The frontend cannot pass account, actor, storage path or guide identifiers.
 */
export async function activateReplacementCandidate(
  ctx: Caller,
  admin: SupabaseClient,
  input: ActivateReplacementInput,
): Promise<ServiceResult<ActivatedReplacement>> {
  if (!isUuid(input.orderId) || !isUuid(input.candidateId)) return fail(400,'invalid_id')
  if (!safeVersion(input.candidateVersion) || !safeVersion(input.logisticsVersion) ||
    (input.shipmentVersion !== null && !safeVersion(input.shipmentVersion))) return fail(400,'invalid_version')

  const {data: candidate,error: candidateError} = await admin.from('order_voucher_replacement_candidates')
    .select('id, status, storage_bucket, storage_path, size_bytes, content_hash, mime_type')
    .eq('account_id',ctx.accountId)
    .eq('order_id',input.orderId)
    .eq('id',input.candidateId)
    .maybeSingle()
  if (candidateError) return fail(500,'internal_error')
  if (!candidate) return fail(404,'not_found')
  if (candidate.storage_bucket !== ORDER_DOCS_BUCKET) return fail(409,'invalid_storage')

  const {data: file,error: fileError} = await admin.storage.from(ORDER_DOCS_BUCKET)
    .download(candidate.storage_path as string)
  if (fileError || !file) return fail(409,'candidate_file_missing')
  let bytes: Uint8Array
  try {
    bytes = new Uint8Array(await file.arrayBuffer())
  } catch {
    return fail(502,'storage_failed')
  }
  if (bytes.length !== candidate.size_bytes ||
      sha256Hex(bytes) !== candidate.content_hash ||
      sniffMime(bytes) !== candidate.mime_type) {
    return fail(409,'candidate_file_changed')
  }

  const {data,error} = await admin.rpc('activate_shalom_voucher_replacement',{
    p_account:ctx.accountId,p_actor:ctx.userId,p_order:input.orderId,
    p_candidate:input.candidateId,p_expected_candidate_version:input.candidateVersion,
    p_expected_logistics_version:input.logisticsVersion,
    p_expected_shipment_version:input.shipmentVersion,
  })
  if(error) return mapRpcError(error)
  const out=(data ?? {}) as {
    ok?:boolean;reason?:string;activated?:boolean;changed?:boolean;document_id?:string;
    logistics_version?:number;identifier_version?:number|null;guide_changed?:boolean;
    destination_changed?:boolean;recipient_changed?:boolean;notice_pending?:boolean
  }
  if(out.ok!==true || out.activated!==true || !out.document_id){
    const reason=out.reason ?? 'activation_refused'
    return fail(reason==='feature_disabled'?403:reason==='not_found'?404:409,reason)
  }
  if(out.document_id!==input.candidateId || !safeVersion(out.logistics_version) ||
     (out.identifier_version!==null && out.identifier_version!==undefined && !safeVersion(out.identifier_version))){
    return fail(500,'internal_error')
  }
  return {ok:true,status:200,body:{
    activated:true,changed:out.changed===true,document_id:out.document_id,
    logistics_version:out.logistics_version,identifier_version:out.identifier_version??null,
    guide_changed:out.guide_changed===true,destination_changed:out.destination_changed===true,
    recipient_changed:out.recipient_changed===true,
    notice_pending:out.notice_pending===true,
  }}
}
