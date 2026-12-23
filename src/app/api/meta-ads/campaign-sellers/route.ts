import { NextResponse } from 'next/server'
import { ForbiddenError, requireRole, toErrorResponse, type AccountContext } from '@/lib/auth/account'
import { canManageMembers } from '@/lib/auth/roles'
import { supabaseAdmin } from '@/lib/flows/admin-client'

// Which seller gets the conversations of each Meta campaign. Read and written by owner, admin or an operational supervisor.
async function requireConfigurator(): Promise<AccountContext> {
  const ctx = await requireRole('agent')
  if (canManageMembers(ctx.role)) return ctx
  const { data } = await ctx.supabase.from('profiles').select('operational_role').eq('user_id', ctx.userId).maybeSingle()
  if ((data as { operational_role?: string } | null)?.operational_role !== 'supervisor') {
    throw new ForbiddenError('Only an owner, admin or supervisor can set campaign sellers')
  }
  return ctx
}

/** Same rule as campaign_seller_eligible() in SQL, which is what decides at assignment time. */
async function eligibleSellers(accountId: string) {
  const { data, error } = await supabaseAdmin()
    .from('profiles')
    .select('user_id, full_name')
    .eq('account_id', accountId)
    .in('account_role', ['owner', 'admin', 'agent'])
    .in('operational_role', ['commercial', 'supervisor'])
    .order('full_name')
  if (error) throw new Error('sellers_unavailable')
  return (data ?? []) as Array<{ user_id: string; full_name: string | null }>
}

export async function GET() {
  try {
    const ctx = await requireConfigurator()
    const [campaigns, sellers] = await Promise.all([
      supabaseAdmin().rpc('campaign_seller_overview', { p_account: ctx.accountId }),
      eligibleSellers(ctx.accountId),
    ])
    if (campaigns.error) throw new Error('campaigns_unavailable')
    return NextResponse.json({ campaigns: campaigns.data ?? [], sellers })
  } catch (err) {
    return toErrorResponse(err)
  }
}

export async function PUT(request: Request) {
  try {
    const ctx = await requireConfigurator()
    const body = (await request.json().catch(() => null)) as { campaign_id?: unknown; seller_user_id?: unknown } | null
    const campaignId = body?.campaign_id
    const sellerId = body?.seller_user_id
    if (typeof campaignId !== 'string' || !/^[0-9]{6,25}$/.test(campaignId) || (sellerId !== null && typeof sellerId !== 'string')) {
      return NextResponse.json({ error: 'campaign_id and seller_user_id (or null) are required' }, { status: 400 })
    }
    const admin = supabaseAdmin()

    if (sellerId === null) {
      const { error } = await admin.from('meta_campaign_sellers').delete().eq('account_id', ctx.accountId).eq('campaign_id', campaignId)
      if (error) throw new Error('save_failed')
      return NextResponse.json({ success: true })
    }

    if (!(await eligibleSellers(ctx.accountId)).some((s) => s.user_id === sellerId)) {
      return NextResponse.json({ error: 'That member cannot be a campaign seller' }, { status: 422 })
    }
    // The campaign must be one this account's catalog knows.
    const { data: ad, error: adError } = await admin
      .from('meta_ads_ads').select('ad_id').eq('account_id', ctx.accountId).eq('campaign_id', campaignId).limit(1)
    if (adError) throw new Error('save_failed')
    const { data: campaign, error: campaignError } = await admin
      .from('meta_ads_campaigns').select('campaign_id').eq('account_id', ctx.accountId).eq('campaign_id', campaignId).limit(1)
    if (campaignError) throw new Error('save_failed')
    if (!ad?.length && !campaign?.length) return NextResponse.json({ error: 'Campaign not found' }, { status: 404 })

    const { error } = await admin.from('meta_campaign_sellers').upsert(
      { account_id: ctx.accountId, campaign_id: campaignId, seller_user_id: sellerId, updated_by: ctx.userId, updated_at: new Date().toISOString() },
      { onConflict: 'account_id,campaign_id' },
    )
    if (error) throw new Error('save_failed')
    return NextResponse.json({ success: true })
  } catch (err) {
    return toErrorResponse(err)
  }
}
