import { NextResponse } from "next/server";

import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { supabaseAdmin } from "@/lib/flows/admin-client";
import { isDestinationFlow, isProductFlow } from "@/lib/flows/deferred-destination";

/**
 * How follow-up lanes see one flow. `automatic` comes from what the flow records and cannot be edited here; `paymentReminder` is
 * the only mark a person sets. Accounts without a lane settings row get `available: false` and nothing to edit. Marking a flow
 * does not switch lanes on.
 */
async function authorize(context: { params: Promise<{ id: string }> }) {
  const { id } = await context.params;
  const ctx = await requireRole("agent");
  const { data } = await ctx.supabase.from("flows").select("id").eq("id", id).eq("account_id", ctx.accountId).maybeSingle();
  if (!data) return { response: NextResponse.json({ error: "Flow not found" }, { status: 404 }) };
  const db = supabaseAdmin();
  const settings = await db.from("account_flow_followup_settings").select("mode, product_field_id, destination_field_id").eq("account_id", ctx.accountId).maybeSingle();
  return { db, flowId: id, accountId: ctx.accountId, settings: settings.error ? null : (settings.data as { product_field_id?: string; destination_field_id?: string } | null) };
}

export async function GET(_request: Request, context: { params: Promise<{ id: string }> }) {
  let target: Awaited<ReturnType<typeof authorize>>;
  try { target = await authorize(context); } catch (err) { return toErrorResponse(err); }
  if ("response" in target) return target.response;
  const { db, flowId, accountId, settings } = target;
  if (!settings) return NextResponse.json({ available: false });
  const [nodes, role] = await Promise.all([
    db.from("flow_nodes").select("node_type, config").eq("flow_id", flowId),
    db.from("flow_followup_roles").select("role").eq("account_id", accountId).eq("flow_id", flowId).maybeSingle(),
  ]);
  if (nodes.error || role.error) return NextResponse.json({ error: "Could not read the flow role" }, { status: 500 });
  const list = (nodes.data ?? []) as Array<{ node_type: string; config: unknown }>;
  const fields = settings.product_field_id && settings.destination_field_id ? { productFieldId: settings.product_field_id, destinationFieldId: settings.destination_field_id } : null;
  const automatic = !fields ? null : isProductFlow(list, fields) ? "product" : isDestinationFlow(list, fields) ? "destination" : null;
  return NextResponse.json({ available: true, automatic, paymentReminder: Boolean(role.data) });
}

export async function PUT(request: Request, context: { params: Promise<{ id: string }> }) {
  let target: Awaited<ReturnType<typeof authorize>>;
  try { target = await authorize(context); } catch (err) { return toErrorResponse(err); }
  if ("response" in target) return target.response;
  const { db, flowId, accountId, settings } = target;
  if (!settings) return NextResponse.json({ error: "Follow-up lanes are not set up for this account" }, { status: 409 });
  const body = (await request.json().catch(() => null)) as { paymentReminder?: unknown } | null;
  if (typeof body?.paymentReminder !== "boolean") return NextResponse.json({ error: "paymentReminder must be true or false" }, { status: 400 });
  const { error } = body.paymentReminder
    ? await db.from("flow_followup_roles").upsert({ account_id: accountId, flow_id: flowId, role: "payment_reminder" }, { onConflict: "account_id,flow_id" })
    : await db.from("flow_followup_roles").delete().eq("account_id", accountId).eq("flow_id", flowId);
  if (error) return NextResponse.json({ error: "Could not save the flow role" }, { status: 500 });
  return NextResponse.json({ paymentReminder: body.paymentReminder });
}
