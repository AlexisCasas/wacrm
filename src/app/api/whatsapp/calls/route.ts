import { NextResponse } from 'next/server'
import { requireRole, toErrorResponse } from '@/lib/auth/account'
import { canOperateWhatsAppCalling, canReceiveIncomingCall } from '@/lib/auth/operational-role'
import { assertCallingOperator, type CallingAccess } from '@/lib/whatsapp/calling-operator-access'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { checkRateLimit, rateLimitResponse, RATE_LIMITS } from '@/lib/rate-limit'
import { decrypt, encrypt } from '@/lib/whatsapp/encryption'
import { isWhatsAppCallingPhoneEnabled, isWhatsAppCallingPilotAllowed } from '@/lib/whatsapp/calling-pilot'
import { effectiveCallDuration } from '@/lib/whatsapp/calling-duration'
import {
  callWhatsApp,
  getWhatsAppCallPermission,
  sendWhatsAppCallPermissionRequest,
} from '@/lib/whatsapp/calling-api'

const CALL_ID_PATTERN = /^wacid\.[A-Za-z0-9._~+/=-]{1,512}$/
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i

type CallConfig = {
  phone_number_id: string
  access_token: string
  messaging_account_id: string | null
  status: string
}

type IncomingClaimRow = {
  phone_number_id: string
  customer_phone: string | null
  customer_bsuid: string | null
  customer_parent_bsuid: string | null
  direction: string | null
  state: string
  terminal_status: string | null
  signal_status: string | null
  accepted_by_user_id: string | null
  rejected_by_user_id: string | null
  ended_by_user_id: string | null
  session_sdp_expires_at: string | null
  claimed_by_user_id: string | null
  claim_expires_at: string | null
  inbound_route: string | null
}

/** Whether this profile is the recipient of an incoming call. */
function isCallRecipient(access: CallingAccess, call: { inbound_route?: string | null }): boolean {
  return canReceiveIncomingCall(access.accountRole, access.area, call.inbound_route)
}

/** The same server-side gate is used by the thread controls and global alert.
 * Never allow the notification to advertise a call that cannot be claimed. */
function incomingClaimAvailable(call: IncomingClaimRow, userId: string, now: number): boolean {
  return isWhatsAppCallingPilotAllowed(
    call.phone_number_id, call.customer_phone, call.customer_bsuid, call.customer_parent_bsuid,
  ) && call.direction === 'USER_INITIATED'
    && ['offered', 'ringing', 'connected'].includes(call.state)
    && !call.terminal_status && !call.signal_status
    && !call.accepted_by_user_id && !call.rejected_by_user_id && !call.ended_by_user_id
    && typeof call.session_sdp_expires_at === 'string'
    && Date.parse(call.session_sdp_expires_at) > now
    && (
      !call.claimed_by_user_id
      || (typeof call.claim_expires_at === 'string' && Date.parse(call.claim_expires_at) <= now)
      || call.claimed_by_user_id === userId
    )
}

type CallTarget = {
  key: string
  phone: string | null
  bsuid: string | null
  parentBsuid: string | null
}

function normalizePhone(value: unknown): string | null {
  if (typeof value !== 'string') return null
  const digits = value.replace(/\D/g, '').slice(0, 20)
  return /^\d{6,20}$/.test(digits) ? digits : null
}

function validBsuid(value: unknown): string | null {
  return typeof value === 'string' && /^[A-Za-z0-9._~-]{1,256}$/.test(value)
    ? value
    : null
}

async function loadConfig(accountId: string): Promise<CallConfig | null> {
  const { data, error } = await supabaseAdmin()
    .from('whatsapp_config')
    .select('phone_number_id,access_token,messaging_account_id,status')
    .eq('account_id', accountId)
    .maybeSingle()
  if (error) {
    console.error('[calling/api] WhatsApp config lookup failed', { code: error.code ?? 'unknown' })
    throw new Error('calling_config_lookup_failed')
  }
  return data as CallConfig | null
}

async function loadCallTarget(
  accountId: string,
  callId: string | null,
  contactId: string | null,
): Promise<CallTarget | null> {
  const db = supabaseAdmin()

  if (callId) {
    const { data, error } = await db
      .from('whatsapp_call_sessions')
      .select('customer_key,customer_phone,customer_bsuid,customer_parent_bsuid')
      .eq('account_id', accountId)
      .eq('call_id', callId)
      .maybeSingle()
    if (error) {
      console.error('[calling/api] call target lookup failed', { code: error.code ?? 'unknown' })
      throw new Error('calling_target_lookup_failed')
    }
    if (!data) return null
    const phone = normalizePhone(data.customer_phone)
    const bsuid = validBsuid(data.customer_bsuid)
    const parentBsuid = validBsuid(data.customer_parent_bsuid)
    const key = bsuid ?? parentBsuid ?? phone
    return key ? { key, phone, bsuid, parentBsuid } : null
  }

  if (!contactId) return null
  const { data: contact, error: contactError } = await db
    .from('contacts')
    .select('id,phone')
    .eq('account_id', accountId)
    .eq('id', contactId)
    .maybeSingle()
  if (contactError) {
    console.error('[calling/api] contact lookup failed', { code: contactError.code ?? 'unknown' })
    throw new Error('calling_contact_lookup_failed')
  }
  if (!contact) return null

  const { data: identityRows, error: identityError } = await db
    .from('contact_identities')
    .select('value')
    .eq('account_id', accountId)
    .eq('contact_id', contactId)
    .eq('kind', 'bsuid')
    .limit(1)
  if (identityError) {
    console.error('[calling/api] contact BSUID lookup failed', { code: identityError.code ?? 'unknown' })
    throw new Error('calling_contact_identity_lookup_failed')
  }
  const { data: parentRows, error: parentError } = await db
    .from('contact_identities')
    .select('value')
    .eq('account_id', accountId)
    .eq('contact_id', contactId)
    .eq('kind', 'parent_bsuid')
    .limit(1)
  if (parentError) {
    console.error('[calling/api] contact parent BSUID lookup failed', { code: parentError.code ?? 'unknown' })
    throw new Error('calling_contact_identity_lookup_failed')
  }

  const phone = normalizePhone(contact.phone)
  const bsuid = validBsuid(identityRows?.[0]?.value)
  const parentBsuid = validBsuid(parentRows?.[0]?.value)
  const key = bsuid ?? parentBsuid ?? phone
  return key ? { key, phone, bsuid, parentBsuid } : null
}

function metaTarget(target: CallTarget) {
  if (target.phone) return { userWaId: target.phone }
  const recipient = target.bsuid ?? target.parentBsuid
  return recipient ? { recipient } : null
}

type SignalCallRow = {
  phone_number_id: string
  call_id: string
  direction: 'USER_INITIATED' | 'BUSINESS_INITIATED' | null
  contact_id: string | null
  conversation_id: string | null
  customer_key: string | null
  customer_phone: string | null
  customer_bsuid: string | null
  customer_parent_bsuid: string | null
  claimed_by_user_id: string | null
  last_claimed_by_user_id: string | null
  claimed_at: string | null
  claim_expires_at: string | null
  initiated_by_user_id: string | null
  accepted_by_user_id: string | null
  rejected_by_user_id: string | null
  ended_by_user_id: string | null
  biz_opaque_callback_data: string | null
  agent_sdp_encrypted: string | null
  agent_sdp_type: 'offer' | 'answer' | null
  agent_sdp_expires_at: string | null
  terminal_status: 'reserved' | 'acknowledged' | 'unknown' | null
  signal_status: 'reserved' | 'acknowledged' | 'unknown' | null
  signal_action: 'pre_accept' | 'accept' | null
  state: string
}

function validSdp(value: unknown): value is string {
  return typeof value === 'string'
    && value.length > 0
    && value.length <= 65_536
    && /^v=0(?:\r?\n)/.test(value)
}

async function loadSignalCall(accountId: string, callId: string): Promise<SignalCallRow | null> {
  const { data, error } = await supabaseAdmin()
    .from('whatsapp_call_sessions')
    .select('phone_number_id,call_id,direction,contact_id,conversation_id,customer_key,customer_phone,customer_bsuid,customer_parent_bsuid,claimed_by_user_id,last_claimed_by_user_id,claimed_at,claim_expires_at,initiated_by_user_id,accepted_by_user_id,rejected_by_user_id,ended_by_user_id,biz_opaque_callback_data,agent_sdp_encrypted,agent_sdp_type,agent_sdp_expires_at,terminal_status,signal_status,signal_action,state')
    .eq('account_id', accountId)
    .eq('call_id', callId)
    .maybeSingle()
  if (error) {
    console.error('[calling/api] signal call lookup failed', { code: error.code ?? 'unknown' })
    throw new Error('calling_signal_lookup_failed')
  }
  return data as SignalCallRow | null
}

async function loadAccessToken(config: CallConfig): Promise<string | null> {
  try {
    return decrypt(config.access_token)
  } catch {
    console.error('[calling/api] WhatsApp access token decryption failed')
    return null
  }
}

async function pruneExpiredSdp(): Promise<void> {
  const { error } = await supabaseAdmin().rpc('whatsapp_call_sdp_prune', { p_limit: 25 })
  if (error) {
    console.error('[calling/api] expired SDP cleanup failed', { code: error.code ?? 'unknown' })
  }
}

/**
 * GET /api/whatsapp/calls
 * Lists this account's recent calls. A call_id query returns one call;
 * decrypted SDP is returned only to the active claimant or outbound initiator.
 */
export async function GET(request: Request) {
  try {
    const actor = await requireRole('agent')
    const { accountId, userId } = actor
    const access = await assertCallingOperator(actor, { read: true })
    // Commercial only ever sees the incoming calls routed to it.
    const fullOperator = canOperateWhatsAppCalling(access.accountRole, access.area)
    const url = new URL(request.url)
    const pilotContactId = url.searchParams.get('pilot_contact_id')
    if (pilotContactId !== null) {
      if (!UUID_PATTERN.test(pilotContactId)) {
        return NextResponse.json({ error: 'Invalid pilot_contact_id' }, { status: 400 })
      }
      // Eligibility is evaluated on the server against the tenant's actual
      // business number and a private, single-customer allowlist. Never expose
      // the list, and do not call Meta merely to decide whether to show the UI.
      const config = await loadConfig(accountId)
      if (!config || config.status !== 'connected') {
        return NextResponse.json({ pilot_allowed: false }, { headers: { 'Cache-Control': 'no-store' } })
      }
      const target = await loadCallTarget(accountId, null, pilotContactId)
      return NextResponse.json({
        pilot_allowed: Boolean(target && isWhatsAppCallingPilotAllowed(config.phone_number_id, target.phone, target.bsuid, target.parentBsuid)),
      }, { headers: { 'Cache-Control': 'no-store' } })
    }
    // The Inbox-wide ring banner needs only eligible, active offers. Restrict
    // this endpoint to the already-enabled single business pilot, and never
    // return SDP, customer numbers, BSUIDs or claims to the banner.
    const alertQuery = url.searchParams.get('inbox_alerts')
    if (alertQuery !== null) {
      if (alertQuery !== '1') {
        return NextResponse.json({ error: 'Invalid inbox_alerts' }, { status: 400 })
      }
      const config = await loadConfig(accountId)
      if (!config || config.status !== 'connected' || !isWhatsAppCallingPhoneEnabled(config.phone_number_id)) {
        return NextResponse.json({ calls: [] }, { headers: { 'Cache-Control': 'no-store' } })
      }
      const { data, error } = await supabaseAdmin()
        .from('whatsapp_call_sessions')
        .select('phone_number_id,customer_phone,customer_bsuid,customer_parent_bsuid,conversation_id,customer_name,created_at,direction,state,terminal_status,signal_status,accepted_by_user_id,rejected_by_user_id,ended_by_user_id,session_sdp_expires_at,claimed_by_user_id,claim_expires_at,inbound_route')
        .eq('account_id', accountId)
        .eq('phone_number_id', config.phone_number_id)
        .eq('direction', 'USER_INITIATED')
        .in('state', ['offered', 'ringing'])
        .order('created_at', { ascending: false })
        .limit(50)
      if (error) {
        console.error('[calling/api] inbox alert lookup failed', { code: error.code ?? 'unknown' })
        return NextResponse.json({ error: 'Failed to load incoming calls' }, { status: 500 })
      }
      const now = Date.now()
      const calls = (data ?? [])
        .filter((call) => Boolean(call.conversation_id) && isCallRecipient(access, call)
          && incomingClaimAvailable(call, userId, now))
        .map((call) => ({
          conversation_id: call.conversation_id,
          customer_name: call.customer_name,
          created_at: call.created_at,
          expires_at: call.session_sdp_expires_at,
        }))
        // Show the longest-waiting eligible caller first if several ring.
        .reverse()
      return NextResponse.json({ calls }, { headers: { 'Cache-Control': 'no-store' } })
    }

    await pruneExpiredSdp()
    const db = supabaseAdmin()
    const callId = url.searchParams.get('call_id')

    if (callId) {
      if (!CALL_ID_PATTERN.test(callId)) {
        return NextResponse.json({ error: 'Invalid call_id' }, { status: 400 })
      }
      const { data: call, error } = await db
        .from('whatsapp_call_sessions')
        .select('id,phone_number_id,call_id,contact_id,conversation_id,initiated_by_user_id,accepted_by_user_id,rejected_by_user_id,ended_by_user_id,direction,customer_key,customer_phone,customer_bsuid,customer_parent_bsuid,customer_name,state,claimed_by_user_id,claimed_at,claim_expires_at,started_at,ended_at,duration_seconds,created_at,updated_at,session_sdp_encrypted,session_sdp_type,session_sdp_expires_at,terminal_status,signal_status,inbound_route,inbound_route_reason,inbound_routed_at')
        .eq('account_id', accountId)
        .eq('call_id', callId)
        .maybeSingle()
      if (error) {
        console.error('[calling/api] call detail lookup failed', { code: error.code ?? 'unknown' })
        return NextResponse.json({ error: 'Failed to load call' }, { status: 500 })
      }
      if (!call || (!fullOperator
        && !(call.direction === 'USER_INITIATED' && isCallRecipient(access, call)))) {
        return NextResponse.json({ error: 'Call not found' }, { status: 404 })
      }

      const now = Date.now()
      const ownsClaim = call.claimed_by_user_id === userId
        && typeof call.claim_expires_at === 'string'
        && Date.parse(call.claim_expires_at) > now
      const callIsActive = !['terminated','failed','rejected'].includes(call.state)
      const pilotAllowed = isWhatsAppCallingPilotAllowed(call.phone_number_id, call.customer_phone, call.customer_bsuid, call.customer_parent_bsuid)
      const ownsOutboundCall = call.direction === 'BUSINESS_INITIATED' && call.initiated_by_user_id === userId
      const canReadSession = callIsActive && !call.terminal_status && call.signal_status !== 'unknown' && pilotAllowed && (ownsClaim || ownsOutboundCall)
      const sdpIsFresh = typeof call.session_sdp_expires_at === 'string'
        && Date.parse(call.session_sdp_expires_at) > now
      let session: { sdp_type: 'offer' | 'answer'; sdp: string } | null = null

      if (canReadSession && sdpIsFresh && call.session_sdp_encrypted
        && (call.session_sdp_type === 'offer' || call.session_sdp_type === 'answer')) {
        try {
          session = {
            sdp_type: call.session_sdp_type,
            sdp: decrypt(call.session_sdp_encrypted),
          }
        } catch {
          console.error('[calling/api] ephemeral SDP decryption failed')
        }
      }

      const safeCall = { ...call, duration_seconds: effectiveCallDuration(call) }
      delete safeCall.session_sdp_encrypted
      return NextResponse.json({
        call: safeCall,
        session,
        session_available: Boolean(session),
        claim_owned_by_me: ownsClaim,
        initiated_by_me: ownsOutboundCall,
      })
    }

    let listQuery = db
      .from('whatsapp_call_sessions')
      .select('id,phone_number_id,call_id,contact_id,conversation_id,initiated_by_user_id,accepted_by_user_id,rejected_by_user_id,ended_by_user_id,direction,customer_key,customer_phone,customer_bsuid,customer_parent_bsuid,customer_name,state,claimed_by_user_id,claimed_at,claim_expires_at,started_at,ended_at,duration_seconds,created_at,updated_at,session_sdp_type,session_sdp_expires_at,terminal_status,signal_status,inbound_route,inbound_route_reason,inbound_routed_at')
      .eq('account_id', accountId)
    if (!fullOperator) {
      listQuery = listQuery.eq('direction', 'USER_INITIATED').eq('inbound_route', 'commercial')
    }
    const { data, error } = await listQuery
      .order('created_at', { ascending: false })
      .limit(50)
    if (error) {
      console.error('[calling/api] call list lookup failed', { code: error.code ?? 'unknown' })
      return NextResponse.json({ error: 'Failed to list calls' }, { status: 500 })
    }

    const actorIds = [...new Set((data ?? []).flatMap((call) => [
      call.initiated_by_user_id,
      call.accepted_by_user_id,
      call.rejected_by_user_id,
      call.ended_by_user_id,
    ]).filter((value): value is string => typeof value === 'string' && value.length > 0))]
    const actorNameById = new Map<string, string>()
    if (actorIds.length > 0) {
      const { data: actorProfiles, error: actorProfilesError } = await db
        .from('profiles')
        .select('user_id,full_name')
        .eq('account_id', accountId)
        .in('user_id', actorIds)
        .limit(actorIds.length)
      if (actorProfilesError) {
        console.error('[calling/api] call history actor lookup failed', {
          code: actorProfilesError.code ?? 'unknown',
        })
      } else {
        for (const actor of actorProfiles ?? []) {
          if (typeof actor.user_id === 'string' && typeof actor.full_name === 'string' && actor.full_name.trim()) {
            actorNameById.set(actor.user_id, actor.full_name.trim())
          }
        }
      }
    }

    const now = Date.now()
    const calls = (data ?? []).map((call) => {
      const ownsClaim = call.claimed_by_user_id === userId
        && typeof call.claim_expires_at === 'string'
        && Date.parse(call.claim_expires_at) > now
      const ownsOutboundCall = call.direction === 'BUSINESS_INITIATED'
        && call.initiated_by_user_id === userId
      const callIsActive = !['terminated','failed','rejected'].includes(call.state)
      const pilotAllowed = isWhatsAppCallingPilotAllowed(call.phone_number_id, call.customer_phone, call.customer_bsuid, call.customer_parent_bsuid)
      return {
        ...call,
        duration_seconds: effectiveCallDuration(call),
        initiated_by_name: call.initiated_by_user_id
          ? actorNameById.get(call.initiated_by_user_id) ?? null
          : null,
        accepted_by_name: call.accepted_by_user_id
          ? actorNameById.get(call.accepted_by_user_id) ?? null
          : null,
        rejected_by_name: call.rejected_by_user_id
          ? actorNameById.get(call.rejected_by_user_id) ?? null
          : null,
        ended_by_name: call.ended_by_user_id
          ? actorNameById.get(call.ended_by_user_id) ?? null
          : null,
        claim_owned_by_me: ownsClaim,
        initiated_by_me: ownsOutboundCall,
        claim_available: isCallRecipient(access, call) && incomingClaimAvailable(call, userId, now),
        session_available: Boolean(
          callIsActive && !call.terminal_status && call.signal_status !== 'unknown' && pilotAllowed && (ownsClaim || ownsOutboundCall)
          && call.session_sdp_type
          && call.session_sdp_expires_at
          && Date.parse(call.session_sdp_expires_at) > now
        ),
      }
    })
    return NextResponse.json({ calls })
  } catch (error) {
    return toErrorResponse(error)
  }
}

/**
 * POST /api/whatsapp/calls
 * Actions: claim, release, renew_claim, check_permission, request_permission, connect, pre_accept, accept, reject, terminate.
 * Actual connect/accept signaling is reserved for CALL-03 when WebRTC
 * can supply a browser-generated SDP offer/answer.
 */
export async function POST(request: Request) {
  try {
    const actor = await requireRole('agent')
    const { accountId, userId } = actor
    const limit = checkRateLimit(`calling:${userId}`, RATE_LIMITS.send)
    if (!limit.success) return rateLimitResponse(limit)

    const body = await request.json().catch(() => null) as Record<string, unknown> | null
    if (!body || typeof body !== 'object') {
      return NextResponse.json({ error: 'Request body must be a JSON object' }, { status: 400 })
    }

    const action = typeof body.action === 'string' ? body.action : ''
    const callId = typeof body.call_id === 'string' ? body.call_id.trim() : ''
    const contactId = typeof body.contact_id === 'string' ? body.contact_id.trim() : ''

    // Must precede pruning, SDP lookup, claim RPCs and Meta side effects.
    // The only possible exception after demotion is owned-call cleanup.
    await assertCallingOperator(actor, { action, callId })
    await pruneExpiredSdp()

    if (['claim','release','renew_claim'].includes(action)) {
      if (!CALL_ID_PATTERN.test(callId)) {
        return NextResponse.json({ error: 'A valid call_id is required' }, { status: 400 })
      }
      const db = supabaseAdmin()
      const { data: callRow, error: callLookupError } = await db
        .from('whatsapp_call_sessions')
        .select('phone_number_id,customer_phone,customer_bsuid,customer_parent_bsuid')
        .eq('account_id', accountId)
        .eq('call_id', callId)
        .maybeSingle()
      if (callLookupError) {
        console.error('[calling/api] claim target lookup failed', { code: callLookupError.code ?? 'unknown' })
        return NextResponse.json({ error: 'Failed to locate call' }, { status: 500 })
      }
      if (!callRow) return NextResponse.json({ error: 'Call not found' }, { status: 404 })
      if (action !== 'release'
        && !isWhatsAppCallingPilotAllowed(callRow.phone_number_id, callRow.customer_phone, callRow.customer_bsuid, callRow.customer_parent_bsuid)) {
        return NextResponse.json({ error: 'WhatsApp Calling is disabled for this customer' }, { status: 403 })
      }

      const rpcName = action === 'claim' ? 'whatsapp_call_claim'
        : action === 'renew_claim' ? 'whatsapp_call_claim_renew'
        : 'whatsapp_call_release'
      const { data, error } = await db.rpc(rpcName, {
        p_account_id: accountId,
        p_phone_number_id: callRow.phone_number_id,
        p_call_id: callId,
        p_actor_user_id: userId,
      })
      if (error) {
        console.error('[calling/api] call claim operation failed', { code: error.code ?? 'unknown' })
        if (error.code === '42501') {
          return NextResponse.json({ error: 'You are not allowed to claim or release this call' }, { status: 403 })
        }
        return NextResponse.json({ error: 'Call claim operation failed' }, { status: 500 })
      }
      if (data !== true) {
        return NextResponse.json({
          error: action === 'claim' ? 'Call is already claimed or no longer available'
            : action === 'renew_claim' ? 'Call claim has expired or is no longer owned by you'
            : 'Call is not claimed by you',
        }, { status: 409 })
      }
      return NextResponse.json({ success: true, action, lease_seconds: action === 'claim' || action === 'renew_claim' ? 90 : 0 })
    }

    if (action === 'connect') {
      const contactId = typeof body.contact_id === 'string' ? body.contact_id.trim() : ''
      const conversationId = typeof body.conversation_id === 'string' ? body.conversation_id.trim() : ''
      const requestId = typeof body.request_id === 'string' ? body.request_id.trim() : ''
      const session = body.session && typeof body.session === 'object'
        ? body.session as Record<string, unknown>
        : null
      const offer = session?.sdp_type === 'offer' && validSdp(session.sdp) ? session.sdp : ''
      if (!UUID_PATTERN.test(contactId) || !UUID_PATTERN.test(conversationId)
        || !UUID_PATTERN.test(requestId) || !offer) {
        return NextResponse.json({ error: 'Valid contact_id, conversation_id, request_id and SDP offer are required' }, { status: 400 })
      }

      const config = await loadConfig(accountId)
      if (!config || config.status !== 'connected') {
        return NextResponse.json({ error: 'WhatsApp account is not connected' }, { status: 409 })
      }
      const target = await loadCallTarget(accountId, null, contactId)
      if (!target) return NextResponse.json({ error: 'WhatsApp contact not found' }, { status: 404 })
      if (!isWhatsAppCallingPilotAllowed(config.phone_number_id, target.phone, target.bsuid, target.parentBsuid)) {
        return NextResponse.json({ error: 'WhatsApp Calling is disabled for this customer' }, { status: 403 })
      }
      const targetArgs = metaTarget(target)
      if (!targetArgs) return NextResponse.json({ error: 'Contact has no usable WhatsApp identity' }, { status: 409 })
      const accessToken = await loadAccessToken(config)
      if (!accessToken) return NextResponse.json({ error: 'WhatsApp credentials are unavailable' }, { status: 503 })

      const encryptedOffer = encrypt(offer)
      const offerExpiresAt = new Date(Date.now() + 5 * 60 * 1000).toISOString()
      const db = supabaseAdmin()
      const { data: attemptData, error: attemptError } = await db.rpc('whatsapp_call_outbound_attempt_begin', {
        p_account_id: accountId,
        p_phone_number_id: config.phone_number_id,
        p_request_id: requestId,
        p_actor_user_id: userId,
        p_contact_id: contactId,
        p_conversation_id: conversationId,
        p_customer_key: target.key,
        p_customer_phone: target.phone,
        p_customer_bsuid: target.bsuid,
        p_customer_parent_bsuid: target.parentBsuid,
        p_customer_name: null,
        p_agent_sdp_encrypted: encryptedOffer,
        p_agent_sdp_expires_at: offerExpiresAt,
      })
      if (attemptError) {
        console.error('[calling/api] outbound attempt begin failed', { code: attemptError.code ?? 'unknown' })
        if (attemptError.code === '42501') return NextResponse.json({ error: 'Contact, conversation or account does not match' }, { status: 403 })
        return NextResponse.json({ error: 'Could not reserve outbound call attempt' }, { status: 500 })
      }
      const attempt = attemptData as {
        attempt_id?: string
        state?: string
        call_id?: string | null
        callback_data?: string
        created?: boolean
      }
      if (!attempt.created) {
        if (attempt.state === 'submitted' && typeof attempt.call_id === 'string') {
          return NextResponse.json({ success: true, call_id: attempt.call_id, duplicate: true }, { status: 200 })
        }
        if (attempt.state === 'failed') {
          return NextResponse.json({
            error: 'This request was already rejected or blocked. Use a new request_id only after reviewing the failure.',
            code: 'call_attempt_failed',
          }, { status: 409 })
        }
        return NextResponse.json({
          error: 'This outbound call request is already pending or has an uncertain result. Do not submit it again with the same request_id.',
          code: attempt.state === 'unknown' ? 'call_attempt_unknown' : 'call_attempt_pending',
        }, { status: 409 })
      }

      let permission: Awaited<ReturnType<typeof getWhatsAppCallPermission>>
      try {
        permission = await getWhatsAppCallPermission({
          phoneNumberId: config.phone_number_id,
          accessToken,
          ...targetArgs,
        })
      } catch (error) {
        console.error('[calling/api] outbound permission lookup failed', {
          status: typeof error === 'object' && error !== null && 'httpStatus' in error
            ? Number((error as { httpStatus?: unknown }).httpStatus) || 'unknown'
            : 'unknown',
        })
        await supabaseAdmin().rpc('whatsapp_call_outbound_attempt_fail', {
          p_account_id: accountId,
          p_phone_number_id: config.phone_number_id,
          p_request_id: requestId,
          p_actor_user_id: userId,
          p_state: 'failed',
          p_failure_code: 'permission_lookup_failed',
        })
        return NextResponse.json({ error: 'Could not verify current Meta call permission' }, { status: 503 })
      }

      const permissionIsCurrent = permission.status === 'permanent'
        || (permission.status === 'temporary'
          && typeof permission.expirationTime === 'number'
          && permission.expirationTime * 1000 > Date.now())
      if (!permission.canStartCall || !permissionIsCurrent) {
        await supabaseAdmin().rpc('whatsapp_call_outbound_attempt_fail', {
          p_account_id: accountId,
          p_phone_number_id: config.phone_number_id,
          p_request_id: requestId,
          p_actor_user_id: userId,
          p_state: 'failed',
          p_failure_code: 'call_permission_not_current',
        })
        return NextResponse.json({
          error: 'A current approved WhatsApp call permission is required before connecting',
          code: 'call_permission_required',
          permission,
        }, { status: 409 })
      }

      try {
        const result = await callWhatsApp({
          phoneNumberId: config.phone_number_id,
          accessToken,
          messagingAccountId: config.messaging_account_id,
          action: {
            action: 'connect',
            ...(target.phone ? { to: target.phone } : {}),
            ...(!target.phone && (target.bsuid || target.parentBsuid)
              ? { recipient: target.bsuid ?? target.parentBsuid ?? undefined }
              : {}),
            session: { sdp_type: 'offer', sdp: offer },
            bizOpaqueCallbackData: attempt.callback_data ?? requestId,
          },
        })
        if (result.action !== 'connect') throw new Error('unexpected_call_connect_response')
        const { data: completed, error: completeError } = await supabaseAdmin().rpc('whatsapp_call_outbound_attempt_complete', {
          p_account_id: accountId,
          p_phone_number_id: config.phone_number_id,
          p_request_id: requestId,
          p_actor_user_id: userId,
          p_call_id: result.callId,
          p_agent_sdp_encrypted: encryptedOffer,
          p_agent_sdp_expires_at: offerExpiresAt,
        })
        if (completeError || completed !== true) {
          console.error('[calling/api] outbound attempt completion failed', { code: completeError?.code ?? (completed === false ? 'not_completed' : 'unknown') })
          await supabaseAdmin().rpc('whatsapp_call_outbound_attempt_fail', {
            p_account_id: accountId,
            p_phone_number_id: config.phone_number_id,
            p_request_id: requestId,
            p_actor_user_id: userId,
            p_state: 'unknown',
            p_failure_code: 'local_completion_failed',
          })
          return NextResponse.json({
            success: true,
            call_id: result.callId,
            session_persisted: false,
            warning: 'Meta accepted the request but WACRM could not finish local persistence. Do not retry this request_id.',
          }, { status: 202 })
        }
        return NextResponse.json({ success: true, call_id: result.callId, session_persisted: true }, { status: 201 })
      } catch (error) {
        const status = typeof error === 'object' && error !== null && 'httpStatus' in error
          ? Number((error as { httpStatus?: unknown }).httpStatus)
          : 0
        const attemptState = status >= 400 && status < 500 ? 'failed' : 'unknown'
        await supabaseAdmin().rpc('whatsapp_call_outbound_attempt_fail', {
          p_account_id: accountId,
          p_phone_number_id: config.phone_number_id,
          p_request_id: requestId,
          p_actor_user_id: userId,
          p_state: attemptState,
          p_failure_code: attemptState === 'failed' ? 'meta_request_rejected' : 'meta_request_outcome_unknown',
        })
        console.error('[calling/api] outbound connect failed', { status: status || 'unknown', attempt_state: attemptState })
        return NextResponse.json({
          error: attemptState === 'failed' ? 'Meta rejected the outbound call request' : 'The outbound call result is unknown; check call history before retrying',
          code: attemptState === 'failed' ? 'meta_call_rejected' : 'meta_call_outcome_unknown',
        }, { status: attemptState === 'failed' ? 502 : 202 })
      }
    }

    if (['pre_accept','accept','reject','terminate'].includes(action)) {
      if (!CALL_ID_PATTERN.test(callId)) {
        return NextResponse.json({ error: 'A valid call_id is required' }, { status: 400 })
      }
      const config = await loadConfig(accountId)
      if (!config || config.status !== 'connected') {
        return NextResponse.json({ error: 'WhatsApp account is not connected' }, { status: 409 })
      }
      const call = await loadSignalCall(accountId, callId)
      if (!call || call.phone_number_id !== config.phone_number_id) {
        return NextResponse.json({ error: 'Call not found' }, { status: 404 })
      }
      if (!isWhatsAppCallingPilotAllowed(config.phone_number_id, call.customer_phone, call.customer_bsuid, call.customer_parent_bsuid)) {
        return NextResponse.json({ error: 'WhatsApp Calling is disabled for this customer' }, { status: 403 })
      }
      if ((action === 'pre_accept' || action === 'accept') && call.terminal_status) {
        return NextResponse.json({ error: 'Call closure is in progress; signaling is blocked', code: 'terminal_in_progress' }, { status: 409 })
      }
      const accessToken = await loadAccessToken(config)
      if (!accessToken) return NextResponse.json({ error: 'WhatsApp credentials are unavailable' }, { status: 503 })

      const signalDb = supabaseAdmin()
      const reserveSignal = async (signalAction: 'pre_accept' | 'accept', requestId: string) =>
        signalDb.rpc('whatsapp_call_signal_begin', {
          p_account_id: accountId,
          p_phone_number_id: call.phone_number_id,
          p_call_id: callId,
          p_actor_user_id: userId,
          p_request_id: requestId,
          p_action: signalAction,
          p_expected_claimed_at: call.claimed_at,
        })
      const finishSignal = async (requestId: string, outcome: 'acknowledged' | 'unknown') => {
        const { data, error } = await signalDb.rpc('whatsapp_call_signal_finish', {
          p_account_id: accountId,
          p_phone_number_id: call.phone_number_id,
          p_call_id: callId,
          p_actor_user_id: userId,
          p_request_id: requestId,
          p_outcome: outcome,
          p_conversation_id: typeof body.conversation_id === 'string' && UUID_PATTERN.test(body.conversation_id)
            ? body.conversation_id : null,
        })
        if (error || data !== outcome) {
          console.error('[calling/api] signaling completion unverified', { code: error?.code ?? 'outcome_mismatch' })
          return false
        }
        return true
      }
      const signalNotReserved = (result: string) => {
        const code = result === 'terminal_in_progress' ? 'terminal_in_progress'
          : result === 'unknown' ? 'signal_outcome_unknown'
          : result === 'in_progress' ? 'signal_in_progress' : 'signal_claim_conflict'
        return NextResponse.json({
          error: 'Call signaling is unavailable or already in progress; do not repeat the Meta action',
          code,
        }, { status: 409 })
      }
      const signalUncertain = (signalAction: 'pre_accept' | 'accept', status: 'unknown' | 'reserved') =>
        NextResponse.json({
          success: false, action: signalAction,
          signal_status: status,
          code: status === 'unknown' ? 'signal_outcome_unknown' : 'signal_result_unrecorded',
          error: 'Meta signaling was not confirmed; do not retry automatically',
        }, { status: 202 })

      if (action === 'pre_accept') {
        const incomingSession = body.session && typeof body.session === 'object'
          ? body.session as Record<string, unknown>
          : null
        const incomingAnswer = incomingSession?.sdp_type === 'answer' && validSdp(incomingSession.sdp) ? incomingSession.sdp : ''
        if (call.direction !== 'USER_INITIATED' || !incomingAnswer) {
          return NextResponse.json({ error: 'An inbound call and SDP answer are required' }, { status: 400 })
        }
        if (!['offered','ringing'].includes(call.state)
          || call.accepted_by_user_id || call.rejected_by_user_id || call.ended_by_user_id) {
          return NextResponse.json({ error: 'This incoming call is no longer awaiting acceptance' }, { status: 409 })
        }
        const claimOwned = call.claimed_by_user_id === userId
          && typeof call.claim_expires_at === 'string'
          && Date.parse(call.claim_expires_at) > Date.now()
        if (!claimOwned) return NextResponse.json({ error: 'Claim this incoming call before accepting it' }, { status: 409 })

        let answer = incomingAnswer
        const storedAnswerIsFresh = call.agent_sdp_type === 'answer'
          && typeof call.agent_sdp_expires_at === 'string'
          && Date.parse(call.agent_sdp_expires_at) > Date.now()
        if (call.agent_sdp_encrypted && storedAnswerIsFresh) {
          try {
            answer = decrypt(call.agent_sdp_encrypted)
          } catch {
            return NextResponse.json({ error: 'Stored call answer is unavailable; release and reclaim the call' }, { status: 503 })
          }
        } else {
          const { data, error } = await supabaseAdmin().rpc('whatsapp_call_session_agent_sdp_store', {
            p_account_id: accountId,
            p_phone_number_id: call.phone_number_id,
            p_call_id: callId,
            p_actor_user_id: userId,
            p_agent_sdp_encrypted: encrypt(incomingAnswer),
            p_agent_sdp_expires_at: new Date(Date.now() + 5 * 60 * 1000).toISOString(),
          })
          if (error || data !== true) {
            console.error('[calling/api] inbound SDP storage failed', { code: error?.code ?? 'claim_or_state_conflict' })
            return NextResponse.json({ error: 'Could not store the SDP answer for this call' }, { status: 409 })
          }
        }

        const requestId = crypto.randomUUID()
        const { data: reserved, error: beginError } = await reserveSignal('pre_accept', requestId)
        if (beginError) {
          console.error('[calling/api] pre_accept reservation failed', { code: beginError.code ?? 'unknown' })
          return NextResponse.json({ error: 'Pre-accept reservation unavailable' }, { status: 503 })
        }
        if (reserved === 'already_acknowledged') {
          return NextResponse.json({ success: true, action: 'pre_accept', already_acknowledged: true }, { status: 200 })
        }
        if (reserved !== 'reserved') return signalNotReserved(reserved ?? 'denied')
        try {
          await callWhatsApp({
            phoneNumberId: config.phone_number_id,
            accessToken,
            messagingAccountId: config.messaging_account_id,
            action: {
              action: 'pre_accept',
              callId,
              session: { sdp_type: 'answer', sdp: answer },
              ...(call.biz_opaque_callback_data ? { bizOpaqueCallbackData: call.biz_opaque_callback_data } : {}),
            },
          })
        } catch (error) {
          await finishSignal(requestId, 'unknown')
          console.error('[calling/api] pre_accept Graph outcome unknown', {
            status: typeof error === 'object' && error !== null && 'httpStatus' in error
              ? (error as { httpStatus?: number }).httpStatus ?? 'unknown' : 'unknown',
          })
          return signalUncertain('pre_accept', 'unknown')
        }
        if (!(await finishSignal(requestId, 'acknowledged'))) return signalUncertain('pre_accept', 'reserved')
        return NextResponse.json({ success: true, action: 'pre_accept', sdp_reused: answer !== incomingAnswer }, { status: 200 })
      }

      if (action === 'accept') {
        if (call.direction !== 'USER_INITIATED') {
          return NextResponse.json({ error: 'Only incoming calls can be accepted' }, { status: 400 })
        }
        if (['terminated','failed','rejected'].includes(call.state)
          || call.rejected_by_user_id || call.ended_by_user_id) {
          return NextResponse.json({ error: 'This incoming call is already terminal' }, { status: 409 })
        }
        if (call.accepted_by_user_id) {
          if (call.accepted_by_user_id !== userId) {
            return NextResponse.json({ error: 'This call was accepted by another agent' }, { status: 409 })
          }
          return NextResponse.json({ success: true, action: 'accept', already_accepted: true }, { status: 200 })
        }
        const claimOwned = call.claimed_by_user_id === userId
          && typeof call.claim_expires_at === 'string'
          && Date.parse(call.claim_expires_at) > Date.now()
        if (!claimOwned && call.accepted_by_user_id !== userId) {
          return NextResponse.json({ error: 'Claim this incoming call before accepting it' }, { status: 409 })
        }
        if (call.agent_sdp_type !== 'answer' || !call.agent_sdp_encrypted
          || typeof call.agent_sdp_expires_at !== 'string'
          || Date.parse(call.agent_sdp_expires_at) <= Date.now()) {
          return NextResponse.json({ error: 'A fresh pre_accept SDP answer is required' }, { status: 409 })
        }
        let answer: string
        try { answer = decrypt(call.agent_sdp_encrypted) } catch {
          return NextResponse.json({ error: 'Stored call answer is unavailable' }, { status: 503 })
        }
        const requestId = crypto.randomUUID()
        const { data: reserved, error: beginError } = await reserveSignal('accept', requestId)
        if (beginError) {
          console.error('[calling/api] accept reservation failed', { code: beginError.code ?? 'unknown' })
          return NextResponse.json({ error: 'Accept reservation unavailable' }, { status: 503 })
        }
        if (reserved === 'already_acknowledged') {
          return NextResponse.json({
            success: true, action: 'accept', already_accepted: true, agent_attribution_recorded: true,
          }, { status: 200 })
        }
        if (reserved !== 'reserved') return signalNotReserved(reserved ?? 'denied')

        const alreadyConnected = call.state === 'connected'
        if (!alreadyConnected) {
          try {
            await callWhatsApp({
              phoneNumberId: config.phone_number_id,
              accessToken,
              messagingAccountId: config.messaging_account_id,
              action: {
                action: 'accept',
                callId,
                session: { sdp_type: 'answer', sdp: answer },
                ...(call.biz_opaque_callback_data ? { bizOpaqueCallbackData: call.biz_opaque_callback_data } : {}),
              },
            })
          } catch (error) {
            await finishSignal(requestId, 'unknown')
            console.error('[calling/api] accept Graph outcome unknown', {
              status: typeof error === 'object' && error !== null && 'httpStatus' in error
                ? (error as { httpStatus?: number }).httpStatus ?? 'unknown' : 'unknown',
            })
            return signalUncertain('accept', 'unknown')
          }
        }
        // Acknowledgment and accepted_by_user_id are written atomically by
        // signal_finish. The old separate attribution RPC left another gap.
        if (!(await finishSignal(requestId, 'acknowledged'))) return signalUncertain('accept', 'reserved')
        return NextResponse.json({
          success: true, action: 'accept', already_accepted: alreadyConnected, agent_attribution_recorded: true,
        }, { status: 200 })
      }

      // Reserve the terminal side effect with the same row lock used by claim.
      // Never call Meta before this RPC commits. A failed/unconfirmed Meta
      // response remains reserved and is not retried automatically.
      const suppliedContext = typeof body.termination_context === 'string' ? body.termination_context : null
      if (suppliedContext !== null
        && !['owned_call','claim_cleanup','admin_override'].includes(suppliedContext)) {
        return NextResponse.json({ error: 'Invalid termination context' }, { status: 400 })
      }
      const context = action === 'reject' ? 'reject' : (suppliedContext ?? 'owned_call')
      const expectedClaimedAt = typeof body.claim_epoch === 'string' ? body.claim_epoch : null
      if (context === 'claim_cleanup' && (!expectedClaimedAt || !Number.isFinite(Date.parse(expectedClaimedAt)))) {
        return NextResponse.json({ error: 'An original claim epoch is required for cleanup', code: 'invalid_claim_epoch' }, { status: 400 })
      }
      const terminalRequestId = crypto.randomUUID()
      const db = supabaseAdmin()
      const { data: reserved, error: reserveError } = await db.rpc('whatsapp_call_terminal_reserve', {
        p_account_id: accountId,
        p_phone_number_id: call.phone_number_id,
        p_call_id: callId,
        p_actor_user_id: userId,
        p_request_id: terminalRequestId,
        p_action: action,
        p_context: context,
        p_expected_claimed_at: context === 'claim_cleanup' ? expectedClaimedAt : null,
      })
      if (reserveError) {
        console.error('[calling/api] terminal reservation failed', { code: reserveError.code ?? 'unknown' })
        return NextResponse.json({ error: 'Could not reserve call closure', code: 'terminal_reserve_failed' }, { status: 503 })
      }
      if (reserved === 'already_terminal') {
        return NextResponse.json({ success: true, action, already_terminal: true }, { status: 200 })
      }
      if (reserved === 'not_found') return NextResponse.json({ error: 'Call not found' }, { status: 404 })
      if (reserved === 'denied') return NextResponse.json({ error: 'Call is not owned by this agent or claim has changed', code: 'terminal_claim_conflict' }, { status: 409 })
      if (reserved === 'in_progress') return NextResponse.json({ error: 'Call closure is already reserved; do not retry Meta', code: 'terminal_in_progress' }, { status: 409 })
      if (reserved !== 'reserved') {
        console.error('[calling/api] unexpected terminal reservation outcome')
        return NextResponse.json({ error: 'Unknown terminal reservation result' }, { status: 503 })
      }

      const finishTerminal = async (outcome: 'acknowledged' | 'unknown') => {
        const { data: finished, error: finishError } = await db.rpc('whatsapp_call_terminal_finish', {
          p_account_id: accountId,
          p_phone_number_id: call.phone_number_id,
          p_call_id: callId,
          p_actor_user_id: userId,
          p_request_id: terminalRequestId,
          p_outcome: outcome,
        })
        if (finishError || finished !== true) {
          console.error('[calling/api] terminal reservation completion failed', {
            code: finishError?.code ?? 'not_recorded',
          })
          return false
        }
        return true
      }

      try {
        await callWhatsApp({
          phoneNumberId: config.phone_number_id,
          accessToken,
          messagingAccountId: config.messaging_account_id,
          action: {
            action: action === 'reject' ? 'reject' : 'terminate',
            callId,
            ...(call.biz_opaque_callback_data ? { bizOpaqueCallbackData: call.biz_opaque_callback_data } : {}),
          },
        })
      } catch (metaError) {
        // Any non-confirmation remains ambiguous. Never release/resend.
        await finishTerminal('unknown')
        console.error('[calling/api] terminal Meta outcome unknown', {
          status: typeof metaError === 'object' && metaError !== null && 'httpStatus' in metaError
            ? (metaError as { httpStatus?: number }).httpStatus ?? 'unknown' : 'unknown',
        })
        return NextResponse.json({
          success: false, action, terminal_status: 'unknown',
          code: 'terminal_outcome_unknown',
          error: 'Meta did not confirm the call closure; do not retry automatically',
        }, { status: 202 })
      }
      if (!(await finishTerminal('acknowledged'))) {
        return NextResponse.json({
          success: false, action, terminal_status: 'reserved',
          code: 'terminal_result_unrecorded',
          error: 'Meta acknowledged the request but the result could not be recorded',
        }, { status: 202 })
      }
      const { data: auditRecorded, error: auditError } = await db.rpc('whatsapp_call_session_agent_action', {
        p_account_id: accountId,
        p_phone_number_id: call.phone_number_id,
        p_call_id: callId,
        p_actor_user_id: userId,
        p_action: action === 'reject' ? 'rejected' : 'ended',
        p_conversation_id: typeof body.conversation_id === 'string' ? body.conversation_id : null,
      })
      if (auditError || auditRecorded !== true) {
        console.error('[calling/api] terminal agent attribution failed', { code: auditError?.code ?? 'not_recorded' })
        return NextResponse.json({ success: true, action, terminal_status: 'acknowledged', agent_attribution_recorded: false }, { status: 202 })
      }
      return NextResponse.json({ success: true, action, terminal_status: 'acknowledged', agent_attribution_recorded: true }, { status: 200 })
    }

    if (action !== 'check_permission' && action !== 'request_permission') {
      return NextResponse.json({ error: 'Unsupported Calling action' }, { status: 400 })
    }
    if ((callId && !CALL_ID_PATTERN.test(callId)) || (!callId && !contactId)) {
      return NextResponse.json({ error: 'Provide a valid call_id or contact_id' }, { status: 400 })
    }

    const target = await loadCallTarget(accountId, callId || null, contactId || null)
    if (!target) return NextResponse.json({ error: 'WhatsApp contact or call not found' }, { status: 404 })
    const targetArgs = metaTarget(target)
    if (!targetArgs) return NextResponse.json({ error: 'Contact has no usable WhatsApp identity' }, { status: 409 })

    const config = await loadConfig(accountId)
    if (!config || config.status !== 'connected') {
      return NextResponse.json({ error: 'WhatsApp account is not connected' }, { status: 409 })
    }

    let accessToken: string
    try {
      accessToken = decrypt(config.access_token)
    } catch {
      console.error('[calling/api] WhatsApp access token decryption failed')
      return NextResponse.json({ error: 'WhatsApp credentials are unavailable' }, { status: 503 })
    }

    if (!isWhatsAppCallingPilotAllowed(config.phone_number_id, target.phone, target.bsuid, target.parentBsuid)) {
      return NextResponse.json({ error: 'WhatsApp Calling is disabled for this customer' }, { status: 403 })
    }

    const permission = await getWhatsAppCallPermission({
      phoneNumberId: config.phone_number_id,
      accessToken,
      ...targetArgs,
    })

    if (action === 'check_permission') {
      return NextResponse.json({ permission })
    }

    if (!permission.canRequestPermission) {
      return NextResponse.json({
        error: 'Meta does not currently allow another call permission request for this customer',
        code: 'permission_request_not_allowed',
        permission,
      }, { status: 409 })
    }

    const bodyText = typeof body.body_text === 'string' ? body.body_text : undefined
    const sent = await sendWhatsAppCallPermissionRequest({
      phoneNumberId: config.phone_number_id,
      accessToken,
      messagingAccountId: config.messaging_account_id,
      ...targetArgs,
      bodyText,
    })

    const { error: auditError } = await supabaseAdmin()
      .from('whatsapp_call_permission_requests')
      .insert({
        account_id: accountId,
        phone_number_id: config.phone_number_id,
        customer_key: target.key,
        customer_phone: target.phone,
        customer_bsuid: target.bsuid,
        customer_parent_bsuid: target.parentBsuid,
        actor_user_id: userId,
        message_id: sent.messageId,
        request_type: 'free_form',
      })
    if (auditError) {
      // Meta has already accepted the request. Report the successful send
      // and expose the audit gap instead of inviting a duplicate retry.
      console.error('[calling/api] permission request audit insert failed', { code: auditError.code ?? 'unknown' })
      return NextResponse.json({
        success: true,
        message_id: sent.messageId,
        audit_recorded: false,
      }, { status: 202 })
    }

    return NextResponse.json({
      success: true,
      message_id: sent.messageId,
      audit_recorded: true,
    }, { status: 201 })
  } catch (error) {
    return toErrorResponse(error)
  }
}
