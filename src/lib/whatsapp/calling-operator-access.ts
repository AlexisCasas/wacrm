import { ForbiddenError } from '@/lib/auth/account'
import {
  canAnswerWhatsAppCalls,
  canOperateWhatsAppCalling,
  canReceiveIncomingCall,
  isOperationalRole,
  type OperationalRole,
} from '@/lib/auth/operational-role'
import { isAccountRole, type AccountRole } from '@/lib/auth/roles'
import { supabaseAdmin } from '@/lib/flows/admin-client'

type CallingActor = {
  accountId: string
  userId: string
  role: AccountRole
}

type CallingOperation = {
  action?: string
  callId?: string
  /** GET only. The route then filters every call it returns by profile. */
  read?: boolean
}

export type CallingAccess = {
  accountRole: AccountRole
  area: OperationalRole | null
}

/** Actions on one existing call, authorized against that call's profile. */
const CALL_ACTIONS = ['claim', 'renew_claim', 'release', 'pre_accept', 'accept', 'reject', 'terminate']

/**
 * Authoritative, fresh per-request authorization. The client never supplies
 * account/actor/role values. Server-only: do not import from React components.
 *
 * The only post-demotion escape hatch is a narrowly owned clean-up operation:
 * a previous claimant may release its lease, or the actual initiator/acceptor
 * may terminate the same call. No new calls, claims, signaling, SDP or Meta
 * permission checks are permitted after loss of operational privileges.
 *
 * Incoming calls belong to the profile stored on the call when it started:
 * Commercial or Logistics (Supervisor: both). Outgoing calls, connect and Meta
 * permission checks remain Logistics/Supervisor only.
 */
export async function assertCallingOperator(
  actor: CallingActor,
  operation: CallingOperation = {},
): Promise<CallingAccess> {
  const db = supabaseAdmin()

  const { data: profile, error } = await db
    .from('profiles')
    .select('account_role,operational_role')
    .eq('account_id', actor.accountId)
    .eq('user_id', actor.userId)
    .maybeSingle()

  if (error || !profile || !isAccountRole(profile.account_role)
    || profile.account_role !== actor.role) {
    throw new ForbiddenError('Calling access could not be verified')
  }

  const area = isOperationalRole(profile.operational_role)
    ? profile.operational_role
    : null
  const access: CallingAccess = { accountRole: profile.account_role, area }
  const fullOperator = canOperateWhatsAppCalling(profile.account_role, area)
  const canAnswer = canAnswerWhatsAppCalls(profile.account_role, area)
  const denied = 'Your operational area cannot operate this WhatsApp call'

  if (operation.read && canAnswer) return access

  const callId = operation.callId ?? ''
  const action = operation.action ?? ''
  const onOneCall = CALL_ACTIONS.includes(action) && /^wacid\.[A-Za-z0-9._~+/=-]{1,512}$/.test(callId)
  const cleanup = onOneCall && (action === 'release' || action === 'terminate')

  if (!onOneCall || (!canAnswer && !cleanup)) {
    if (fullOperator) return access
    throw new ForbiddenError(denied)
  }

  const { data: call, error: callError } = await db
    .from('whatsapp_call_sessions')
    .select('direction,state,claimed_by_user_id,accepted_by_user_id,initiated_by_user_id,inbound_route')
    .eq('account_id', actor.accountId)
    .eq('call_id', callId)
    .maybeSingle()

  if (callError) throw new ForbiddenError('Calling access could not be verified')
  if (!call) {
    // The route answers 404 for an unknown call, as before.
    if (fullOperator) return access
    throw new ForbiddenError(denied)
  }

  const allowed = call.direction === 'USER_INITIATED'
    ? canReceiveIncomingCall(profile.account_role, area, call.inbound_route)
    : fullOperator
  if (allowed) return access

  if (!cleanup || ['terminated', 'failed', 'rejected'].includes(call.state)) {
    throw new ForbiddenError(denied)
  }

  const ownsClaim = call.claimed_by_user_id === actor.userId
  const ownsAnsweredCall = call.accepted_by_user_id === actor.userId
  const ownsOutboundCall = call.initiated_by_user_id === actor.userId
    && call.direction === 'BUSINESS_INITIATED'

  if (action === 'release' && ownsClaim) return access
  if (action === 'terminate' && (ownsClaim || ownsAnsweredCall || ownsOutboundCall)) return access

  throw new ForbiddenError('Only the original call operator may finish this call')
}
