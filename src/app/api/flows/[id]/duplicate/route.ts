import { NextResponse } from 'next/server';

import { requireRole, toErrorResponse } from '@/lib/auth/account';
import { supabaseAdmin } from '@/lib/flows/admin-client';
import { isUuid } from '@/lib/flows/folders';

type Context = { params: Promise<{ id: string }> };

/**
 * POST /api/flows/[id]/duplicate — FLOW-DUP-01.
 *
 * Creates an independent DRAFT copy of a flow of the caller's own account
 * ("Copia de <name>", nodes included) in ONE database transaction
 * (duplicate_flow_atomic, migration 20270207000000). Never copies runs,
 * events, waits, contacts or counters, and never activates anything.
 *
 * Requires the 'agent' role (the RPC runs with the service role, which
 * bypasses RLS, so the role and the account are enforced here: the account
 * comes from the session, never from the request).
 */
export async function POST(_request: Request, context: Context) {
  try {
    const ctx = await requireRole('agent');
    const { id } = await context.params;
    if (!isUuid(id))
      return NextResponse.json({ error: 'Invalid flow id' }, { status: 400 });

    // RLS scopes this read to the caller's account: another account's flow is
    // indistinguishable from a missing one.
    const { data: source, error: sourceError } = await ctx.supabase
      .from('flows')
      .select('id')
      .eq('id', id)
      .maybeSingle();
    if (sourceError)
      return NextResponse.json(
        { error: 'Could not load flow' },
        { status: 503 }
      );
    if (!source)
      return NextResponse.json({ error: 'Flow not found' }, { status: 404 });

    const admin = supabaseAdmin();
    const { data, error } = await admin.rpc('duplicate_flow_atomic', {
      p_account_id: ctx.accountId,
      p_user_id: ctx.userId,
      p_flow_id: id,
    });
    if (error) {
      console.error('[flows duplicate] failed', error.code ?? 'no-code');
      if (error.code === 'P0002')
        return NextResponse.json({ error: 'Flow not found' }, { status: 404 });
      return NextResponse.json(
        { error: 'Could not duplicate flow. Nothing was created.' },
        { status: 500 }
      );
    }
    const created = (Array.isArray(data) ? data[0] : data) as {
      flow_id?: string;
    } | null;
    if (!created?.flow_id)
      return NextResponse.json(
        { error: 'Could not duplicate flow' },
        { status: 500 }
      );

    const { data: flow, error: flowError } = await admin
      .from('flows')
      .select('*')
      .eq('id', created.flow_id)
      .eq('account_id', ctx.accountId)
      .maybeSingle();
    if (flowError || !flow)
      return NextResponse.json(
        { error: 'Flow duplicated but could not be loaded' },
        { status: 500 }
      );
    return NextResponse.json({ flow }, { status: 201 });
  } catch (err) {
    return toErrorResponse(err);
  }
}
