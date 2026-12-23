'use client'

import { useCallback, useEffect, useState } from 'react'
import { Loader2 } from 'lucide-react'
import { useTranslations } from 'next-intl'
import { toast } from 'sonner'
import { Input } from '@/components/ui/input'

interface Campaign {
  campaign_id: string
  name: string | null
  effective_status: string | null
  leads_14d: number
  seller_user_id: string | null
}
interface Seller {
  user_id: string
  full_name: string | null
}

/** One seller per Meta campaign. The choice applies to the leads that arrive after it is saved. */
export default function CampaignSellersPage() {
  const t = useTranslations('CampaignSellers')
  const [campaigns, setCampaigns] = useState<Campaign[] | null>(null)
  const [sellers, setSellers] = useState<Seller[]>([])
  const [error, setError] = useState<null | 'forbidden' | 'failed'>(null)
  const [onlyMissing, setOnlyMissing] = useState(false)
  const [search, setSearch] = useState('')
  const [saving, setSaving] = useState<string | null>(null)

  const load = useCallback(async () => {
    try {
      const res = await fetch('/api/meta-ads/campaign-sellers')
      if (res.status === 401 || res.status === 403) return setError('forbidden')
      if (!res.ok) throw new Error('bad status')
      const body = (await res.json()) as { campaigns: Campaign[]; sellers: Seller[] }
      setCampaigns(body.campaigns)
      setSellers(body.sellers)
    } catch {
      setError('failed')
    }
  }, [])

  useEffect(() => {
    void load()
  }, [load])

  const save = async (campaignId: string, sellerId: string | null) => {
    setSaving(campaignId)
    try {
      const res = await fetch('/api/meta-ads/campaign-sellers', {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ campaign_id: campaignId, seller_user_id: sellerId }),
      })
      if (!res.ok) throw new Error('bad status')
      setCampaigns((list) => list?.map((c) => (c.campaign_id === campaignId ? { ...c, seller_user_id: sellerId } : c)) ?? null)
      toast.success(t('saved'))
    } catch {
      toast.error(t('saveFailed'))
    } finally {
      setSaving(null)
    }
  }

  const term = search.trim().toLowerCase()
  const shown = (campaigns ?? []).filter(
    (c) => (!onlyMissing || !c.seller_user_id) && (!term || (c.name ?? c.campaign_id).toLowerCase().includes(term)),
  )

  return (
    <div className="mx-auto w-full max-w-[1000px] space-y-4 p-4 md:p-6">
      <div>
        <h1 className="text-lg font-semibold text-foreground">{t('title')}</h1>
        <p className="text-sm text-muted-foreground">{t('subtitle')}</p>
      </div>
      {error ? (
        <p role="alert" className="text-sm text-muted-foreground">{t(error)}</p>
      ) : campaigns === null ? (
        <Loader2 className="h-5 w-5 animate-spin text-muted-foreground" />
      ) : (
        <>
          <div className="flex flex-wrap items-center gap-3">
            <Input value={search} onChange={(e) => setSearch(e.target.value)} placeholder={t('search')} className="max-w-xs" />
            <label className="flex items-center gap-2 text-sm text-muted-foreground">
              <input type="checkbox" checked={onlyMissing} onChange={(e) => setOnlyMissing(e.target.checked)} />
              {t('onlyMissing')}
            </label>
          </div>
          {shown.length === 0 ? (
            <p className="text-sm text-muted-foreground">{t('empty')}</p>
          ) : (
            <ul className="divide-y divide-border rounded-lg border border-border bg-card">
              {shown.map((c) => {
                const name = c.name ?? c.campaign_id
                // A saved seller who can no longer sell stays visible, so it can be replaced.
                const stale = c.seller_user_id && !sellers.some((s) => s.user_id === c.seller_user_id)
                return (
                  <li key={c.campaign_id} className="flex flex-wrap items-center justify-between gap-3 p-3">
                    <div className="min-w-0">
                      <p className="truncate text-sm font-medium text-foreground">{name}</p>
                      <p className="text-xs text-muted-foreground">
                        {c.effective_status === 'ACTIVE' ? t('active') : t('inactive')} · {t('leads', { count: Number(c.leads_14d) })}
                      </p>
                    </div>
                    <select
                      aria-label={t('sellerFor', { campaign: name })}
                      value={c.seller_user_id ?? ''}
                      disabled={saving === c.campaign_id}
                      onChange={(e) => void save(c.campaign_id, e.target.value || null)}
                      className="rounded-md border border-border bg-background px-2 py-1.5 text-sm text-foreground"
                    >
                      <option value="">{t('noSeller')}</option>
                      {stale && <option value={c.seller_user_id!}>{t('notEligible')}</option>}
                      {sellers.map((s) => (
                        <option key={s.user_id} value={s.user_id}>{s.full_name || s.user_id}</option>
                      ))}
                    </select>
                  </li>
                )
              })}
            </ul>
          )}
        </>
      )}
    </div>
  )
}
