import type { SupabaseClient } from "@supabase/supabase-js";

/** Flows marked «payment reminder» (migration 20270215000000). A read error or a missing table marks nothing. */
export async function paymentReminderFlows(db: SupabaseClient, accountId: string): Promise<Set<string>> {
  const { data, error } = await db.from("flow_followup_roles").select("flow_id").eq("account_id", accountId).eq("role", "payment_reminder");
  return new Set(error ? [] : ((data as Array<{ flow_id: string }> | null) ?? []).map((r) => r.flow_id));
}

type RunRef = { id: string; flow_id: string; current_flow_id?: string | null };
export const isMarked = (run: RunRef, marked: Set<string>) => marked.has(run.flow_id) || Boolean(run.current_flow_id && marked.has(run.current_flow_id));

/**
 * The seller wrote. The database decides in one statement what stops (migration 20270216000000). Without that function no account
 * has a reminder lane, and every active run stops, as always.
 */
export async function pauseRunsForSellerMessage(db: SupabaseClient, accountId: string, contactId: string): Promise<{ message: string } | null> {
  const { error } = await db.rpc("flow_pause_for_seller", { p_account: accountId, p_contact: contactId });
  if (!error) return null;
  if (!["PGRST202", "42883"].includes(error.code ?? "")) return error;
  const fallback = await db.from("flow_runs")
    .update({ status: "paused_by_agent", ended_at: new Date().toISOString(), end_reason: "agent_replied" })
    .eq("account_id", accountId).eq("contact_id", contactId).eq("status", "active");
  return fallback.error;
}

/** The contact's running payment reminder, also one started before it was marked or before the lanes were on. */
export async function activeReminderRuns(db: SupabaseClient, accountId: string, contactId: string): Promise<string[]> {
  const marked = await paymentReminderFlows(db, accountId);
  const { data, error } = await db.from("flow_runs").select("id, flow_id, current_flow_id, lane").eq("account_id", accountId).eq("contact_id", contactId).eq("status", "active");
  if (error) throw new Error("reminder_read_failed");
  return ((data as Array<RunRef & { lane?: string }> | null) ?? []).filter((r) => r.lane === "reminder" || ((r.lane ?? "main") === "main" && isMarked(r, marked))).map((r) => r.id);
}

/** The explicit «Detener recordatorio de pago»: records who and when (ended_by_user_id, ended_at) once the column exists. */
export async function stopReminder(db: SupabaseClient, accountId: string, contactId: string, actorUserId?: string): Promise<number> {
  const ids = await activeReminderRuns(db, accountId, contactId);
  if (!ids.length) return 0;
  const patch = { status: "paused_by_agent", ended_at: new Date().toISOString(), end_reason: "reminder_stopped", wait_until: null, wait_node_key: null, wait_claim_token: null, wait_claimed_at: null };
  const run = (extra: Record<string, unknown>) => db.from("flow_runs").update({ ...patch, ...extra }).in("id", ids).eq("account_id", accountId).eq("status", "active").select("id");
  let { data, error } = await run(actorUserId ? { ended_by_user_id: actorUserId } : {});
  if (error && actorUserId && ["42703", "PGRST204"].includes(error.code ?? "")) ({ data, error } = await run({}));
  if (error) throw new Error("reminder_stop_failed");
  return (data as unknown[] | null)?.length ?? 0;
}
