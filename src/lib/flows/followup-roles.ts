import type { SupabaseClient } from "@supabase/supabase-js";

/** Flows marked «payment reminder» (migration 20270215000000). A read error or a missing table marks nothing. */
export async function paymentReminderFlows(db: SupabaseClient, accountId: string): Promise<Set<string>> {
  const { data, error } = await db.from("flow_followup_roles").select("flow_id").eq("account_id", accountId).eq("role", "payment_reminder");
  return new Set(error ? [] : ((data as Array<{ flow_id: string }> | null) ?? []).map((r) => r.flow_id));
}

type RunRef = { id: string; flow_id: string; current_flow_id?: string | null };
export const isMarked = (run: RunRef, marked: Set<string>) => marked.has(run.flow_id) || Boolean(run.current_flow_id && marked.has(run.current_flow_id));

/**
 * Lane accounts only: the seller wrote. The main run stops, as always, unless it is a payment reminder; the product follow-up is
 * never touched here.
 */
export async function pauseRunsForSellerMessage(db: SupabaseClient, accountId: string, contactId: string): Promise<{ message: string } | null> {
  const marked = await paymentReminderFlows(db, accountId);
  const { data, error } = await db.from("flow_runs").select("id, flow_id, current_flow_id")
    .eq("account_id", accountId).eq("contact_id", contactId).eq("status", "active").eq("lane", "main");
  if (error) return error;
  const ids = ((data as RunRef[] | null) ?? []).filter((r) => !isMarked(r, marked)).map((r) => r.id);
  if (!ids.length) return null;
  const { error: updateError } = await db.from("flow_runs")
    .update({ status: "paused_by_agent", ended_at: new Date().toISOString(), end_reason: "agent_replied" })
    .in("id", ids).eq("account_id", accountId).eq("status", "active");
  return updateError;
}
