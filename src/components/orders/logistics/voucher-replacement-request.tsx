'use client'

import { useCallback, useEffect, useRef, useState } from 'react'
import { useTranslations } from 'next-intl'
import { toast } from 'sonner'
import { FileText, Loader2, Upload } from 'lucide-react'

import { Button } from '@/components/ui/button'
import { Dialog, DialogContent, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog'
import { ACCEPTED_FILES, api, newRequestKey, postJson } from '@/components/orders/logistics/api'

type Candidate = {
  id: string
  reason: Reason
  status: 'pending_review' | 'approved' | 'rejected' | 'withdrawn'
  original_filename: string
  created_at: string
  row_version: number
  reviewed_guide_number: string | null
  reviewed_guide_code: string | null
  reviewed_destination: string | null
  reviewed_dni?: string | null
  reviewed_at: string | null
}
type Preview = {
  eligible: boolean
  requiresSupervisor: boolean
  staging_enabled: boolean
  review_enabled: boolean
  withdraw_enabled: boolean
  activation_enabled: boolean
  destination_change_required: boolean
  guide_change_requires_supervisor?: boolean
  destination_authorized: boolean
  destination_authorization_enabled: boolean
  confirmed_destination: string
  current_recipient_dni?: string | null
  recipient_change_required?: boolean
  recipient_authorized?: boolean
  recipient_authorization_enabled?: boolean
  approved_notice_pending: boolean
  logistics_version: number | null
  shipment_version: number | null
  candidates: Candidate[]
}
const REASONS = ['not_found', 'wrong_destination', 'customer_change', 'other'] as const
type Reason = (typeof REASONS)[number]
const REASON_KEYS: Record<Reason, 'reasons.not_found' | 'reasons.wrong_destination' | 'reasons.customer_change' | 'reasons.other'> = {
  not_found: 'reasons.not_found', wrong_destination: 'reasons.wrong_destination',
  customer_change: 'reasons.customer_change', other: 'reasons.other',
}

/** Only mounted when the server-side QA preview switch is enabled. */
export function VoucherReplacementRequest({ orderId, onChanged, revision }: { orderId: string; onChanged?: () => void; revision?: string }) {
  const t = useTranslations('OrderLogistics.voucherReplacement')
  const [preview, setPreview] = useState<Preview | null>(null)
  const [open, setOpen] = useState(false)
  const [reason, setReason] = useState<Reason>('not_found')
  const [file, setFile] = useState<File | null>(null)
  const [busy, setBusy] = useState(false)
  const [ocrBusy, setOcrBusy] = useState(false)
  const requestKey = useRef<string>(newRequestKey())
  const [reviewing, setReviewing] = useState<Candidate | null>(null)
  const [number, setNumber] = useState('')
  const [code, setCode] = useState('')
  const [destination, setDestination] = useState('')
  const [dni, setDni] = useState('')
  const [approvalKind, setApprovalKind] = useState<'destination' | 'recipient' | null>(null)
  const [approvalReason, setApprovalReason] = useState('')
  const [customerConfirmed, setCustomerConfirmed] = useState(false)

  const path = '/api/orders/logistics/orders/' + orderId + '/voucher-replacement'
  const load = useCallback(async () => {
    const result = await api<Preview>(path)
    setPreview(result.ok ? result.body : null)
  }, [path])
  useEffect(() => {
    const id = window.setTimeout(() => void load(), 0)
    return () => window.clearTimeout(id)
    // `revision` changes when the panel around us does (voucher, state or a customer send): read the preview again.
  }, [load, revision])

  const reset = () => {
    setOpen(false)
    setFile(null)
    requestKey.current = newRequestKey()
  }

  const stage = async () => {
    if (!file || busy) return
    const form = new FormData()
    form.set('file', file)
    form.set('reason', reason)
    form.set('request_key', requestKey.current)
    setBusy(true)
    const result = await api<{ candidate?: Candidate }>(path, { method: 'POST', body: form })
    setBusy(false)
    if (!result.ok) {
      toast.error(t('error') + (result.body.error ? ' (' + result.body.error + ')' : ''))
      return
    }
    toast.success(t('success'))
    reset()
    await load()
  }

  const view = async (candidate: Candidate) => {
    const result = await api<{ url?: string }>(path + '/' + candidate.id + '/url')
    if (!result.ok || !result.body.url) {
      toast.error(t('previewError'))
      return
    }
    window.open(result.body.url, '_blank', 'noopener,noreferrer')
  }


  const startReview = (candidate: Candidate) => {
    setNumber(candidate.reviewed_guide_number ?? '')
    setCode(candidate.reviewed_guide_code ?? '')
    setDestination(candidate.reviewed_destination ?? '')
    // Never prefilled from the previous voucher: the reviewer types what is printed on the new one.
    setDni(candidate.reviewed_dni ?? '')
    setReviewing(candidate)
  }


  // OCR is a suggestion only: never saves review, authorizes destination or activates V2.
  // Preserve any values already typed or reviewed by the operator.
  const readCandidateOcr = async () => {
    if (!reviewing || busy || ocrBusy) return
    const candidateId = reviewing.id
    setOcrBusy(true)
    const result = await postJson<{ fields?: {
      number?: string; code?: string; destination?: string; dni?: string
    } }>(path + '/' + candidateId + '/ocr', {})
    setOcrBusy(false)
    if (!result.ok) {
      toast.warning(t('ocrUnavailable'))
      return
    }
    const fields = result.body.fields ?? {}
    setNumber((value) => value || fields.number || '')
    setCode((value) => value || fields.code || '')
    setDestination((value) => value || fields.destination || '')
    setDni((value) => value || fields.dni || '')
    toast.message(t('ocrReviewHint'))
  }

  const review = async () => {
    if (!reviewing || busy) return
    setBusy(true)
    const response = await postJson<{ changed?: boolean; destination_changed?: boolean; recipient_changed?: boolean }>(
      path + '/' + reviewing.id,
      { action: 'review', number: number.trim(), code: code.trim().toUpperCase(),
        destination: destination.trim(), dni, expected_version: reviewing.row_version },
    )
    setBusy(false)
    if (!response.ok) {
      toast.error(t('errorReview') + (response.body.error ? ' (' + response.body.error + ')' : ''))
      return
    }
    setReviewing(null)
    toast.success(t('reviewSaved'))
    if (response.body.destination_changed) toast.warning(t('destinationNote'))
    if (response.body.recipient_changed) toast.warning(t('recipientNote'))
    await load()
  }

  const withdraw = async (candidate: Candidate) => {
    if (busy || !window.confirm(t('withdrawConfirm'))) return
    setBusy(true)
    const response = await postJson<{ changed?: boolean }>(path + '/' + candidate.id, {
      action: 'withdraw', expected_version: candidate.row_version,
    })
    setBusy(false)
    if (!response.ok) {
      toast.error(t('errorReview') + (response.body.error ? ' (' + response.body.error + ')' : ''))
      return
    }
    toast.success(t('withdrawSuccess'))
    await load()
  }


  const closeApproval = () => {
    setApprovalKind(null)
    setApprovalReason('')
    setCustomerConfirmed(false)
  }

  const authorizeChange = async (candidate: Candidate) => {
    const kind = approvalKind
    const allowed = kind === 'recipient' ? preview?.recipient_authorization_enabled : preview?.destination_authorization_enabled
    if (!kind || !allowed || !preview?.logistics_version ||
        !customerConfirmed || approvalReason.trim().length < 10 || busy) return
    setBusy(true)
    const response = await postJson<{ authorization_id?: string; activated?: boolean }>(
      path + '/' + candidate.id,
      { action: kind === 'recipient' ? 'authorize_recipient' : 'authorize_destination',
        candidate_version: candidate.row_version,
        logistics_version: preview.logistics_version, shipment_version: preview.shipment_version,
        reason: approvalReason.trim(), customer_confirmed: true },
    )
    setBusy(false)
    if (!response.ok) {
      toast.error(t(kind === 'recipient' ? 'recipientApprovalError' : 'destinationApprovalError') +
        (response.body.error ? ' (' + response.body.error + ')' : ''))
      await load()
      return
    }
    toast.success(t(kind === 'recipient' ? 'recipientApprovalSaved' : 'destinationApprovalSaved'))
    closeApproval()
    await load()
  }

  const activate = async (candidate: Candidate) => {
    if (!preview?.activation_enabled || !preview.logistics_version || busy ||
        !window.confirm(t('activateConfirm'))) return
    setBusy(true)
    const response = await postJson<{ activated?: boolean; changed?: boolean; notice_pending?: boolean; destination_changed?: boolean }>(
      path + '/' + candidate.id,
      { action: 'activate', candidate_version: candidate.row_version,
        logistics_version: preview.logistics_version, shipment_version: preview.shipment_version },
    )
    setBusy(false)
    if (!response.ok) {
      toast.error(response.body.error === 'destination_change_requires_separate_approval'
        ? t('destinationBlocked')
        : response.body.error === 'recipient_change_requires_separate_approval'
        ? t('recipientRequiresApproval')
        : t('activateError') + (response.body.error ? ' (' + response.body.error + ')' : ''))
      await load()
      return
    }
    toast.success(t('activateSuccess'))
    if (response.body.destination_changed) toast.success(t('destinationUpdated'))
    if (response.body.notice_pending) toast.warning(t('noticePending'))
    await load()
    onChanged?.()
  }

  if (!preview) return null
  const pending = preview.candidates.find((c) => c.status === 'pending_review')
  const latestApproved = preview.candidates.find((c) => c.status === 'approved')
  if (!pending && !latestApproved && !preview.staging_enabled) return null
  return (
    <section className="space-y-2 rounded-lg border border-border p-3" aria-label={t('title')}>
      <div className="flex items-center justify-between gap-2">
        <h5 className="text-xs font-semibold text-foreground">{t('title')}</h5>
        {!pending && preview.staging_enabled ? (
          <Button type="button" size="sm" variant="outline" className="h-8 gap-1 text-xs" onClick={() => setOpen(true)}>
            <Upload className="size-3.5" aria-hidden />{t('action')}
          </Button>
        ) : null}
      </div>
      <p className="text-xs text-muted-foreground">{t('explanation')}</p>
      {pending ? (
        <div className="space-y-1 rounded-md bg-muted/50 p-2">
          <p className="text-xs font-medium">{pending.reviewed_at ? t('reviewedPendingActivation') : t('pending')}</p>
          <p className="break-all text-xs text-muted-foreground">{pending.original_filename}</p>
          <p className="text-xs text-muted-foreground">{t('reason')}: {t(REASON_KEYS[pending.reason])}</p>
          {pending.reviewed_at ? (
            <p className="text-xs text-muted-foreground">
              {t('guideNumber')}: {pending.reviewed_guide_number} · {t('guideCode')}: {pending.reviewed_guide_code}
              {pending.reviewed_dni ? <> · {t('recipientDni')}: {pending.reviewed_dni}</> : null}
            </p>
          ) : null}
          {preview.guide_change_requires_supervisor ? (
            <p className="rounded border border-border p-2 text-xs text-muted-foreground">{t('guideRequiresSupervisor')}</p>
          ) : null}
          {preview.destination_change_required ? (
            <div className="space-y-1 rounded border border-border p-2 text-xs text-muted-foreground">
              <p>{t('currentDestination')}: {preview.confirmed_destination}</p>
              <p>{t('requestedDestination')}: {pending.reviewed_destination}</p>
              <p>{preview.destination_authorized ? t('destinationApprovedPending') : t('destinationRequiresApproval')}</p>
            </div>
          ) : null}
          {preview.recipient_change_required ? (
            <div className="space-y-1 rounded border border-border p-2 text-xs text-muted-foreground">
              <p>{t('currentRecipientDni')}: {preview.current_recipient_dni}</p>
              <p>{t('requestedRecipientDni')}: {pending.reviewed_dni}</p>
              <p>{preview.recipient_authorized ? t('recipientApprovedPending') : t('recipientRequiresApproval')}</p>
            </div>
          ) : null}
          <div className="flex flex-wrap gap-1">
            <Button type="button" size="sm" variant="ghost" className="h-7 text-xs" onClick={() => void view(pending)}>
              <FileText className="mr-1 size-3.5" aria-hidden />{t('view')}
            </Button>
            {preview.review_enabled ? (
              <Button type="button" size="sm" variant="outline" className="h-7 text-xs" disabled={busy}
                onClick={() => startReview(pending)}>{t('review')}</Button>
            ) : null}
            {preview.destination_authorization_enabled ? (
              <Button type="button" size="sm" variant="outline" className="h-7 text-xs" disabled={busy}
                onClick={() => setApprovalKind('destination')}>{t('approveDestination')}</Button>
            ) : null}
            {preview.recipient_authorization_enabled ? (
              <Button type="button" size="sm" variant="outline" className="h-7 text-xs" disabled={busy}
                onClick={() => setApprovalKind('recipient')}>{t('approveRecipient')}</Button>
            ) : null}
            {preview.activation_enabled && pending.reviewed_at ? (
              <Button type="button" size="sm" variant="default" className="h-7 text-xs" disabled={busy}
                onClick={() => void activate(pending)}>{t('activate')}</Button>
            ) : null}
            {preview.withdraw_enabled ? (
              <Button type="button" size="sm" variant="ghost" className="h-7 text-xs" disabled={busy}
                onClick={() => void withdraw(pending)}>{t('withdraw')}</Button>
            ) : null}
          </div>
        </div>
      ) : null}
      {latestApproved ? (
        <div className="space-y-1 rounded-md border border-border p-2">
          <p className="text-xs font-medium">{t('activeCorrected')}</p>
          <p className="text-xs text-muted-foreground">{latestApproved.original_filename}</p>
          <p className="text-xs text-muted-foreground">{preview.approved_notice_pending ? t('noticePending') : t('noticeSent')}</p>
          <Button type="button" size="sm" variant="ghost" className="h-7 text-xs"
            onClick={() => void view(latestApproved)}>{t('view')}</Button>
        </div>
      ) : null}
      <Dialog open={open} onOpenChange={(next) => { if (!next && !busy) reset(); else if (next) setOpen(true) }}>
        <DialogContent className="sm:max-w-md">
          <DialogHeader><DialogTitle>{t('action')}</DialogTitle></DialogHeader>
          <div className="space-y-3">
            <label className="block space-y-1 text-sm">
              <span>{t('reason')}</span>
              <select className="w-full rounded-md border border-input bg-background p-2" value={reason}
                disabled={busy} onChange={(e) => { setReason(e.target.value as Reason); requestKey.current = newRequestKey() }}>
                {REASONS.map((value) => <option key={value} value={value}>{t(REASON_KEYS[value])}</option>)}
              </select>
            </label>
            <label className="block space-y-1 text-sm">
              <span>{t('file')}</span>
              <input type="file" accept={ACCEPTED_FILES} disabled={busy}
                className="block w-full text-xs" onChange={(e) => {
                  setFile(e.target.files?.[0] ?? null)
                  requestKey.current = newRequestKey()
                }} />
            </label>
            <p className="text-xs text-muted-foreground">{t('notApplied')}</p>
          </div>
          <DialogFooter>
            <Button type="button" variant="outline" disabled={busy} onClick={reset}>{t('cancel')}</Button>
            <Button type="button" disabled={!file || busy} onClick={() => void stage()}>
              {busy ? <Loader2 className="mr-1 size-3.5 animate-spin" /> : null}{t('submit')}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={reviewing !== null} onOpenChange={(next) => { if (!next && !busy) setReviewing(null) }}>
        <DialogContent className="sm:max-w-md">
          <DialogHeader><DialogTitle>{t('review')}</DialogTitle></DialogHeader>
          <div className="space-y-2">
            <Button type="button" variant="outline" disabled={busy || ocrBusy}
              onClick={() => void readCandidateOcr()}>
              {ocrBusy ? <Loader2 className="mr-2 size-4 animate-spin" /> : null}
              {t('readNewVoucherOcr')}
            </Button>
            <p className="text-xs text-muted-foreground">{t('ocrReviewHint')}</p>
          </div>
          <div className="space-y-3">
            <label className="block space-y-1 text-sm">
              <span>{t('guideNumber')}</span>
              <input className="w-full rounded-md border border-input bg-background p-2" type="text"
                value={number} maxLength={12} disabled={busy} inputMode="numeric"
                onChange={(e) => setNumber(e.target.value.replace(/[^0-9]/g, ''))} />
            </label>
            <label className="block space-y-1 text-sm">
              <span>{t('guideCode')}</span>
              <input className="w-full rounded-md border border-input bg-background p-2" type="text"
                value={code} maxLength={6} disabled={busy}
                onChange={(e) => setCode(e.target.value.toUpperCase().replace(/[^A-Z0-9]/g, ''))} />
            </label>
            <label className="block space-y-1 text-sm">
              <span>{t('destination')}</span>
              <input className="w-full rounded-md border border-input bg-background p-2" type="text"
                value={destination} maxLength={150} disabled={busy}
                onChange={(e) => setDestination(e.target.value)} />
            </label>
            <label className="block space-y-1 text-sm">
              <span>{t('recipientDni')}</span>
              <input className="w-full rounded-md border border-input bg-background p-2" type="text"
                value={dni} maxLength={12} disabled={busy} inputMode="numeric"
                onChange={(e) => setDni(e.target.value.replace(/[^0-9]/g, ''))} />
            </label>
            {preview.current_recipient_dni ? (
              <p className="text-xs text-muted-foreground">{t('currentRecipientDni')}: {preview.current_recipient_dni}</p>
            ) : null}
            <p className="text-xs text-muted-foreground">{t('notApplied')}</p>
          </div>
          <DialogFooter>
            <Button type="button" variant="outline" disabled={busy} onClick={() => setReviewing(null)}>{t('cancel')}</Button>
            <Button type="button" disabled={busy || ocrBusy || number.length < 6 || code.length < 3 || destination.trim().length < 1 || dni.length < 8}
              onClick={() => void review()}>{busy ? <Loader2 className="mr-1 size-3.5 animate-spin" /> : null}{t('saveReview')}</Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={approvalKind !== null} onOpenChange={(next) => { if (!next && !busy) closeApproval() }}>
        <DialogContent className="sm:max-w-md">
          <DialogHeader><DialogTitle>{t(approvalKind === 'recipient' ? 'approveRecipient' : 'approveDestination')}</DialogTitle></DialogHeader>
          <div className="space-y-3 text-sm">
            <p className="text-xs text-muted-foreground">{t('approvalDoesNotActivate')}</p>
            {approvalKind === 'recipient' ? (
              <>
                <p>{t('currentRecipientDni')}: {preview.current_recipient_dni}</p>
                <p>{t('requestedRecipientDni')}: {pending?.reviewed_dni ?? ''}</p>
              </>
            ) : (
              <>
                <p>{t('currentDestination')}: {preview.confirmed_destination}</p>
                <p>{t('requestedDestination')}: {pending?.reviewed_destination ?? ''}</p>
              </>
            )}
            <label className="block space-y-1">
              <span>{t('approvalReason')}</span>
              <textarea className="w-full rounded-md border border-input bg-background p-2 text-sm"
                value={approvalReason} maxLength={300} rows={3} disabled={busy}
                onChange={(e) => setApprovalReason(e.target.value)} />
            </label>
            <label className="flex items-start gap-2 text-xs">
              <input type="checkbox" checked={customerConfirmed} disabled={busy}
                onChange={(e) => setCustomerConfirmed(e.target.checked)} />
              <span>{t(approvalKind === 'recipient' ? 'recipientAttestation' : 'customerAttestation')}</span>
            </label>
          </div>
          <DialogFooter>
            <Button type="button" variant="outline" disabled={busy} onClick={closeApproval}>{t('cancel')}</Button>
            <Button type="button" disabled={busy || !pending || !customerConfirmed || approvalReason.trim().length < 10}
              onClick={() => { if (pending) void authorizeChange(pending) }}>{t('saveDestinationApproval')}</Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </section>
  )
}
