import { NextResponse } from 'next/server'

import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { assertConversationOperationalAccess } from '@/lib/conversations/operational-access'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { ORDER_DOCS_BUCKET } from '@/lib/orders/logistics/constants'
import { isUuid } from '@/lib/orders/logistics/files'

// A parcel photo, for the chat history and the order section. The file is private: it is served only to a signed-in member of the account who
// may work the conversation of the order it belongs to.
export async function GET(_request: Request, { params }: { params: Promise<{ photoId: string }> }) {
  try {
    const ctx = await getCurrentAccount()
    const { photoId } = await params
    const notFound = NextResponse.json({ error: 'not_found' }, { status: 404 })
    if (!isUuid(photoId)) return notFound
    const admin = supabaseAdmin()
    const { data: photo } = await admin.from('order_packaging_photos').select('order_id, storage_path, mime_type').eq('account_id', ctx.accountId).eq('id', photoId).maybeSingle()
    if (!photo) return notFound
    const { data: order } = await admin.from('order_confirmations').select('conversation_id').eq('account_id', ctx.accountId).eq('id', photo.order_id).maybeSingle()
    if (!order?.conversation_id) return notFound
    await assertConversationOperationalAccess(ctx.supabase, ctx.accountId, order.conversation_id)
    const { data: file, error } = await admin.storage.from(ORDER_DOCS_BUCKET).download(photo.storage_path)
    if (error || !file) return notFound
    return new NextResponse(await file.arrayBuffer(), {
      headers: { 'Content-Type': photo.mime_type, 'Cache-Control': 'private, max-age=300', 'X-Content-Type-Options': 'nosniff' },
    })
  } catch (error) {
    return toErrorResponse(error)
  }
}
