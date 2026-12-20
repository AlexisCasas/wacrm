import { NextResponse } from "next/server";

import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { supabaseAdmin } from "@/lib/flows/admin-client";
import { activeReminderRuns, stopReminder } from "@/lib/flows/followup-roles";
import { FOLLOW_UP_LANES, followUpConfig, stopFollowUp } from "@/lib/flows/lanes-behaviour";

/** GET: is a product follow-up running for this contact? POST: «Detener seguimiento». Accounts without lanes always answer "none". */
async function authorize(context: { params: Promise<{ id: string }> }) {
  const { id } = await context.params;
  const ctx = await requireRole("agent");
  // RLS-scoped read: a contact of another account is indistinguishable from a missing one.
  const { data } = await ctx.supabase.from("contacts").select("id").eq("id", id).eq("account_id", ctx.accountId).maybeSingle();
  return data ? { accountId: ctx.accountId, userId: ctx.userId, contactId: id } : null;
}
const notFound = () => NextResponse.json({ error: "Contact not found" }, { status: 404 });

export async function GET(_request: Request, context: { params: Promise<{ id: string }> }) {
  let target: Awaited<ReturnType<typeof authorize>>;
  try { target = await authorize(context); } catch (err) { return toErrorResponse(err); }
  if (!target) return notFound();
  const db = supabaseAdmin();
  if (!(await followUpConfig(db, target.accountId))) return NextResponse.json({ active: false, reminder: false, review: 0 });
  const { data, error } = await db.from("flow_runs").select("id").eq("account_id", target.accountId).eq("contact_id", target.contactId).eq("status", "active").in("lane", FOLLOW_UP_LANES).limit(1);
  if (error) return NextResponse.json({ error: "Could not read the follow-up" }, { status: 500 });
  // Messages that waited their turn and could not be decided: a person has to look at the conversation.
  const held = await db.from("flow_inbound_queue").select("stage, review_reason, created_at").eq("account_id", target.accountId).eq("contact_id", target.contactId).eq("state", "review").is("reviewed_at", null).order("created_at", { ascending: true }).limit(50);
  const reminder = await activeReminderRuns(db, target.accountId, target.contactId).catch(() => []);
  return NextResponse.json({ active: Boolean(data?.length), reminder: reminder.length > 0, review: held.data?.length ?? 0, held: held.data ?? [] });
}

export async function POST(request: Request, context: { params: Promise<{ id: string }> }) {
  let target: Awaited<ReturnType<typeof authorize>>;
  try { target = await authorize(context); } catch (err) { return toErrorResponse(err); }
  if (!target) return notFound();
  const db = supabaseAdmin();
  if (!(await followUpConfig(db, target.accountId))) return NextResponse.json({ stopped: 0 });
  const action = ((await request.json().catch(() => null)) as { action?: string } | null)?.action;
  if (action === "stop_reminder") {
    try {
      return NextResponse.json({ stopped: await stopReminder(db, target.accountId, target.contactId, target.userId) });
    } catch {
      return NextResponse.json({ error: "Could not stop the reminder" }, { status: 500 });
    }
  }
  if (action === "review_seen") {
    // Seen, not erased: the message, its stage and why it was held stay on record.
    const { error } = await db.from("flow_inbound_queue").update({ reviewed_at: new Date().toISOString(), reviewed_by: target.userId })
      .eq("account_id", target.accountId).eq("contact_id", target.contactId).eq("state", "review").is("reviewed_at", null);
    return error ? NextResponse.json({ error: "Could not mark as seen" }, { status: 500 }) : NextResponse.json({ seen: true });
  }
  try {
    return NextResponse.json({ stopped: await stopFollowUp(db, target.accountId, target.contactId) });
  } catch {
    return NextResponse.json({ error: "Could not stop the follow-up" }, { status: 500 });
  }
}
