'use client'

import { useCallback, useEffect, useRef, useState } from 'react'
import { useTranslations } from 'next-intl'
import { toast } from 'sonner'
import { FileText, Loader2, Upload } from 'lucide-react'

import { Button } from '@/components/ui/button'
import { Dialog, DialogContent, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog'
import { ACCEPTED_FILES, api, newRequestKey } from '@/components/orders/logistics/api'

type Candidate = {
  id: string
  reason: string
  status: string
  original_filename: string
  created_at: string
}
type Preview = {
  eligible: boolean
  requiresSupervisor: boolean
  staging_enabled: boolean
  candidates: Candidate[]
}
const REASONS = ['not_found', 'wrong_destination', 'customer_change', 'other'] as const
type Reason = (typeof REASONS)[number]

/** Only mounted when the server-side QA preview switch is enabled. */
export function VoucherReplacementRequest({ orderId }: { orderId: string }) {
  const t = useTranslations('OrderLogistics.voucherReplacement')
  const [preview, setPreview] = useState<Preview | null>(null)
  const [open, setOpen] = useState(false)
  const [reason, setReason] = useState<Reason>('not_found')
  const [file, setFile] = useState<File | null>(null)
  const [busy, setBusy] = useState(false)
  const requestKey = useRef<string>(newRequestKey())

  const path = '/api/orders/logistics/orders/' + orderId + '/voucher-replacement'
  const load = useCallback(async () => {
    const result = await api<Preview>(path)
    setPreview(result.ok ? result.body : null)
  }, [path])
  useEffect(() => {
    const id = window.setTimeout(() => void load(), 0)
    return () => window.clearTimeout(id)
  }, [load])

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

  if (!preview) return null
  const pending = preview.candidates.find((c) => c.status === 'pending_review')
  if (!pending && !preview.staging_enabled) return null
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
          <p className="text-xs font-medium">{t('pending')}</p>
          <p className="break-all text-xs text-muted-foreground">{pending.original_filename}</p>
          <p className="text-xs text-muted-foreground">{t('reason')}: {t('reasons.' + pending.reason)}</p>
          <Button type="button" size="sm" variant="ghost" className="h-7 text-xs" onClick={() => void view(pending)}>
            <FileText className="mr-1 size-3.5" aria-hidden />{t('view')}
          </Button>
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
                {REASONS.map((value) => <option key={value} value={value}>{t('reasons.' + value)}</option>)}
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
    </section>
  )
}
