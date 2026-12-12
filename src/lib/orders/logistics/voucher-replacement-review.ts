import type { SupabaseClient } from '@supabase/supabase-js'
import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { fail, mapRpcError, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

type Caller = Pick<LogisticsCaller, 'userId' | 'accountId'>

export interface CandidateActionBody {
  changed: boolean
  row_version: number
  /** Review alone NEVER activates V2. */
  activated: false
  destination_changed?: boolean
  /** The reviewed DNI names someone else than the current voucher. */
  recipient_changed?: boolean
}

export interface ReviewCandidateInput {
  orderId: unknown
  candidateId: unknown
  number: unknown
  code: unknown
  destination: unknown
  dni: unknown
  expectedVersion: unknown
}
export interface WithdrawCandidateInput {
  orderId: unknown
  candidateId: unknown
  expectedVersion: unknown
}

const VALID_NUMBER = /^[0-9]{6,12}$/
const VALID_CODE = /^[A-Z0-9]{3,6}$/
/** DNI (8 digits) or carne de extranjeria (up to 12); the database repeats the check. */
const VALID_DNI = /^[0-9]{8,12}$/
const expectedVersion = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v >= 1

function settle(data: unknown, error: {code?: string;message?:string} | null, reviewed: boolean): ServiceResult<CandidateActionBody> {
  if (error) return mapRpcError(error)
  const out = (data ?? {}) as {ok?:boolean;reason?:string;changed?:boolean;row_version?:number;destination_changed?:boolean;recipient_changed?:boolean}
  if (!out.ok) {
    const code = out.reason ?? 'rejected'
    return fail(code === 'feature_disabled' ? 403 : code === 'not_found' ? 404 : 409, code)
  }
  if (!Number.isSafeInteger(out.row_version) || (out.row_version ?? 0) < 1) return fail(500, 'internal_error')
  return {
    ok: true, status: 200,
    body: { changed: out.changed === true, row_version: out.row_version as number, activated: false,
      ...(reviewed ? {destination_changed: out.destination_changed === true, recipient_changed: out.recipient_changed === true} : {}) },
  }
}

export async function reviewReplacementCandidate(
  ctx: Caller, admin: SupabaseClient, input: ReviewCandidateInput,
): Promise<ServiceResult<CandidateActionBody>> {
  if (!isUuid(input.orderId) || !isUuid(input.candidateId)) return fail(400,'invalid_id')
  if (!expectedVersion(input.expectedVersion)) return fail(400,'invalid_version')
  if (typeof input.number !== 'string' || !VALID_NUMBER.test(input.number) ||
      typeof input.code !== 'string' || !VALID_CODE.test(input.code) ||
      typeof input.destination !== 'string' || input.destination.trim().length < 1 ||
      input.destination.trim().length > 150) return fail(400,'invalid_identifiers')
  if (typeof input.dni !== 'string' || !VALID_DNI.test(input.dni)) return fail(400,'invalid_dni')

  const {data,error} = await admin.rpc('review_shalom_voucher_replacement', {
    p_account:ctx.accountId,p_actor:ctx.userId,p_order:input.orderId,p_candidate:input.candidateId,
    p_number:input.number,p_code:input.code,p_destination:input.destination.trim(),p_dni:input.dni,
    p_expected_version:input.expectedVersion,
  })
  return settle(data,error,true)
}

export async function withdrawReplacementCandidate(
  ctx: Caller,admin:SupabaseClient,input:WithdrawCandidateInput,
):Promise<ServiceResult<CandidateActionBody>> {
  if(!isUuid(input.orderId)||!isUuid(input.candidateId))return fail(400,'invalid_id')
  if(!expectedVersion(input.expectedVersion))return fail(400,'invalid_version')
  const {data,error}=await admin.rpc('withdraw_shalom_voucher_replacement',{
    p_account:ctx.accountId,p_actor:ctx.userId,p_order:input.orderId,p_candidate:input.candidateId,
    p_expected_version:input.expectedVersion,
  })
  return settle(data,error,false)
}
