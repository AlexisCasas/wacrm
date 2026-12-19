import { NextResponse } from "next/server";

import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { supabaseAdmin } from "@/lib/flows/admin-client";
import { FOLLOW_UP_LANES, followUpConfig, stopFollowUp } from "@/lib/flows/lanes-behaviour";

/** GET: is a product follow-up running for this contact? POST: «Detener seguimiento». Accounts without lanes always answer "none". */
async function authorize(context: { params: Promise<{ id: string }> }) {
  const { id } = await context.params;
  const ctx = await requireRole("agent");
  // RLS-scoped read: a contact of another account is indistinguishable from a missing one.
  const { data } = await ctx.supabase.from("contacts").select("id").eq("id", id).eq("account_id", ctx.accountId).maybeSingle();
  return data ? { accountId: ctx.accountId, contactId: id } : null;
}
const notFound = () => NextResponse.json({ error: "Contact not found" }, { status: 404 });

export async function GET(_request: Request, context: { params: Promise<{ id: string }> }) {
  let target: Awaited<ReturnType<typeof authorize>>;
  try { target = await authorize(context); } catch (err) { return toErrorResponse(err); }
  if (!target) return notFound();
  const db = supabaseAdmin();
  if (!(await followUpConfig(db, target.accountId))) return NextResponse.json({ active: false });
  const { data, error } = await db.from("flow_runs").select("id").eq("account_id", target.accountId).eq("contact_id", target.contactId).eq("status", "active").in("lane", FOLLOW_UP_LANES).limit(1);
  if (error) return NextResponse.json({ error: "Could not read the follow-up" }, { status: 500 });
  return NextResponse.json({ active: Boolean(data?.length) });
}

export async function POST(_request: Request, context: { params: Promise<{ id: string }> }) {
  let target: Awaited<ReturnType<typeof authorize>>;
  try { target = await authorize(context); } catch (err) { return toErrorResponse(err); }
  if (!target) return notFound();
  const db = supabaseAdmin();
  if (!(await followUpConfig(db, target.accountId))) return NextResponse.json({ stopped: 0 });
  try {
    return NextResponse.json({ stopped: await stopFollowUp(db, target.accountId, target.contactId) });
  } catch {
    return NextResponse.json({ error: "Could not stop the follow-up" }, { status: 500 });
  }
}
