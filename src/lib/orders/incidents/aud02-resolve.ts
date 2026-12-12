import type { SupabaseClient } from '@supabase/supabase-js'

// F3 AUD-02: closing side of aud02-record.ts. Called only after a PERSON associated the voucher with an order. It goes through the existing
// F3-01A RPCs (take, then resolve), so the history stays append-only and the database keeps the permission rules: Logistics closes an incident
// that is free or already theirs, a Supervisor closes any. An automatic association never reaches this function.

export type Aud02Resolution =
  | 'disabled' // incidents are OFF for the account
  | 'none' // no open AUD-02 for this voucher (never recorded, or already resolved)
  | 'stale' // the voucher is not associated with that order any more
  | 'resolved'
  | 'left_open' // someone else holds it, or it changed meanwhile: a person closes it
  | 'error'

type Incident = { id: string; status: string; row_version: number; assignee_user_id: string | null }
type RpcOutcome = { ok?: boolean; reason?: string; row_version?: number } | null

export async function maybeResolveAud02Incident(
  admin: SupabaseClient,
  ctx: { accountId: string; userId: string },
  documentId: string,
  orderId: string,
): Promise<Aud02Resolution> {
  try {
    const { data: settings, error: settingsError } = await admin
      .from('logistics_incident_settings')
      .select('enabled')
      .eq('account_id', ctx.accountId)
      .maybeSingle()
    if (settingsError || (settings as { enabled?: boolean } | null)?.enabled !== true) return 'disabled'

    const { data: found, error: findError } = await admin
      .from('logistics_incidents')
      .select('id, status, row_version, assignee_user_id')
      .eq('account_id', ctx.accountId)
      .eq('type_code', 'AUD-02')
      .eq('subject_kind', 'document')
      .eq('subject_id', documentId)
      .eq('cause_key', '')
      .neq('status', 'resolved')
      .maybeSingle()
    if (findError) return 'error'
    const incident = found as Incident | null
    if (!incident) return 'none'

    // The cause is gone only if the source says so now.
    const { data: source, error: sourceError } = await admin
      .from('order_documents')
      .select('kind, association, order_id')
      .eq('account_id', ctx.accountId)
      .eq('id', documentId)
      .maybeSingle()
    if (sourceError || !source) return 'error'
    const d = source as { kind: string; association: string; order_id: string | null }
    if (d.kind !== 'voucher' || d.association === 'pending' || d.order_id !== orderId) return 'stale'

    // The keys carry the incident version: a retry replays, a later reopening gets new ones.
    let version = incident.row_version
    if (incident.status === 'detected') {
      const { data, error } = await admin.rpc('assign_logistics_incident', {
        p_account: ctx.accountId,
        p_actor: ctx.userId,
        p_request_key: `aud02-take:${incident.id}:${version}`,
        p_incident: incident.id,
        p_expected_version: version,
        p_assignee: ctx.userId,
        p_action: 'Asociacion manual del voucher',
      })
      const taken = data as RpcOutcome
      if (error) return 'error'
      if (taken?.ok !== true || typeof taken.row_version !== 'number') return 'left_open'
      version = taken.row_version
    }

    const { data, error } = await admin.rpc('resolve_logistics_incident', {
      p_account: ctx.accountId,
      p_actor: ctx.userId,
      p_request_key: `aud02-done:${incident.id}:${version}`,
      p_incident: incident.id,
      p_expected_version: version,
      p_resolution: 'Voucher asociado manualmente a un pedido',
      p_evidence: [{ kind: 'order_document', ref_id: documentId }],
    })
    if (error) return 'error'
    return (data as RpcOutcome)?.ok === true ? 'resolved' : 'left_open'
  } catch {
    // The association already happened; an audit outage must not turn it into a failure.
    return 'error'
  }
}
