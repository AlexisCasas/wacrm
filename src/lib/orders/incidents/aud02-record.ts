import type { SupabaseClient } from '@supabase/supabase-js'
import type { AmbiguousMatchEvidence } from './ambiguous-match-evidence'

// F3 AUD-02: isolated optional incident write using the pre-existing
// idempotent F3-01A RPC. No new grants, migration, cron or request route.
// This never changes vouchers, orders, conversations or payment state.
export async function maybeRecordAud02Incident(
  admin: SupabaseClient,
  ctx: { accountId: string; userId: string },
  documentId: string,
  evidence: AmbiguousMatchEvidence,
): Promise<'disabled' | 'stale' | 'recorded' | 'error'> {
  try {
    if (evidence.reason !== 'ambiguous' || evidence.candidate_count < 2) return 'stale'
    const { data: settings, error: settingsError } = await admin
      .from('logistics_incident_settings')
      .select('enabled')
      .eq('account_id', ctx.accountId)
      .maybeSingle()
    if (settingsError || (settings as { enabled?: boolean } | null)?.enabled !== true) return 'disabled'

    // Recheck the SOURCE after OCR/matching, before a privileged write:
    // another operator may have already manually associated the voucher.
    const { data: document, error: lookupError } = await admin
      .from('order_documents')
      .select('id, kind, status, association, order_id, ocr_status')
      .eq('account_id', ctx.accountId)
      .eq('id', documentId)
      .maybeSingle()
    if (lookupError || !document) return 'error'
    const d = document as { kind: string; status: string; association: string; order_id: string | null; ocr_status: string }
    if (d.kind !== 'voucher' || d.status !== 'pending_review' ||
        d.association !== 'pending' || d.order_id !== null || d.ocr_status !== 'done') return 'stale'

    // No candidate identities, OCR values, DNI or phone in incident notes.
    // account + actor are always server-authenticated, never browser input.
    const { data, error } = await admin.rpc('create_logistics_incident', {
      p_account: ctx.accountId,
      p_actor: ctx.userId,
      p_request_key: `aud02:${documentId}:${ctx.userId}`,
      p_type: 'AUD-02',
      p_subject_kind: 'document',
      p_subject_id: documentId,
      p_cause_key: '',
      p_cause: 'Voucher con asociacion ambigua',
      p_evidence: [
        { kind: 'order_document', ref_id: documentId },
        { kind: 'note', note: `revision manual requerida; candidatos=${evidence.candidate_count}` },
      ],
    })
    return !error && (data as { ok?: boolean } | null)?.ok === true ? 'recorded' : 'error'
  } catch {
    // The original voucher-processing response remains pending even if the
    // optional incident subsystem is unavailable.
    return 'error'
  }
}
