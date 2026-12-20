import type { SupabaseClient } from "@supabase/supabase-js";

import { isDestinationFlow, isProductFlow, type DeferredDestinationSettings } from "./deferred-destination";

/**
 * What an account with follow-up lanes does differently (migration 20270212000000). Three answers, never two: «off» is only what
 * the database demonstrably says (no table, no row, or mode off); a read that fails, or a switched-on row that cannot be used, is
 * «unknown», and nothing is sent on the strength of it.
 *
 * Flows are classified by what they RECORD, never by their name: a product flow writes the product field, a destination flow writes the
 * destination field and no product.
 */
export interface FollowUpConfig extends DeferredDestinationSettings {
  mode: "on" | "draining";
}
export type LaneState = { state: "off" } | { state: "unknown" } | { state: "on"; config: FollowUpConfig };

/** Table or column not there yet: the migrations are not applied, which is a proven «off». */
const ABSENT = new Set(["42P01", "PGRST205", "42703", "PGRST204"]);
const RECENT_MS = 5 * 60_000;
const provenOff = new Map<string, number>();

export async function laneState(db: SupabaseClient, accountId: string): Promise<LaneState> {
  try {
    const { data, error } = await db
      .from("account_flow_followup_settings").select("mode, product_field_id, destination_field_id").eq("account_id", accountId).maybeSingle();
    if (error && !ABSENT.has(error.code ?? "")) return { state: "unknown" };
    const row = error ? null : data as { mode?: string; product_field_id?: string; destination_field_id?: string } | null;
    if (row?.mode !== "on" && row?.mode !== "draining") {
      provenOff.set(accountId, Date.now());
      return { state: "off" };
    }
    provenOff.delete(accountId);
    if (!row.product_field_id || !row.destination_field_id) return { state: "unknown" };
    return { state: "on", config: { mode: row.mode, productFieldId: row.product_field_id, destinationFieldId: row.destination_field_id } };
  } catch {
    return { state: "unknown" };
  }
}

export async function followUpConfig(db: SupabaseClient, accountId: string): Promise<FollowUpConfig | null> {
  const lanes = await laneState(db, accountId);
  return lanes.state === "on" ? lanes.config : null;
}

/**
 * Only for a pass ALREADY walking a contact whose turn can no longer be confirmed: may it go on as an account without lanes?
 * Yes if the database says so now, or said so for this account moments ago (the pass started then). Entry points never use this.
 */
export async function mayContinueUnconfirmed(db: SupabaseClient, accountId: string): Promise<boolean> {
  const lanes = await laneState(db, accountId);
  if (lanes.state === "off") return true;
  return lanes.state === "unknown" && Date.now() - (provenOff.get(accountId) ?? 0) < RECENT_MS;
}

type NodeLike = { node_type: string; config: unknown };
export { isDestinationFlow, isProductFlow };

/** The literal product values a flow records. A templated value identifies nothing. */
function productValues(nodes: Iterable<NodeLike>, fieldId: string): Set<string> {
  const out = new Set<string>();
  for (const node of nodes) {
    const config = node.config as { field?: unknown; value?: unknown } | null;
    if (node.node_type === "set_contact_field" && config?.field === `custom:${fieldId}` && typeof config.value === "string" && config.value && !config.value.includes("{{")) out.add(config.value);
  }
  return out;
}

/** Same product only on reliable identity: the same flow, or exactly the same literal value in the product field. */
export function sameProduct(a: { flowId: string; nodes: Iterable<NodeLike> }, b: { flowId: string; nodes: Iterable<NodeLike> }, productFieldId: string): boolean {
  if (a.flowId === b.flowId) return true;
  const values = productValues(a.nodes, productFieldId);
  return [...productValues(b.nodes, productFieldId)].some((v) => values.has(v));
}

export async function recordDestinationUse(db: SupabaseClient, row: { accountId: string; contactId: string; wamid: string; runId: string; use?: "destination" | "other_flow" }): Promise<void> {
  const { error } = await db.from("flow_inbound_uses").upsert(
    { account_id: row.accountId, contact_id: row.contactId, message_wamid: row.wamid, use: row.use ?? "destination", run_id: row.runId },
    { onConflict: "account_id,message_wamid", ignoreDuplicates: true },
  );
  // Not recorded = it counts as a reply, which only ever sends LESS.
  if (error) console.error("[flows] destination use not recorded:", error.code ?? "error");
}

/** Of these customer messages, the ones that were NOT used to serve a destination. A read error keeps them all. */
export async function repliesAboutTheProduct(db: SupabaseClient, accountId: string, replies: Array<{ id: string; message_id?: string | null }>, forReminder = false): Promise<Array<{ id: string }>> {
  const wamids = replies.map((r) => r.message_id).filter((v): v is string => Boolean(v));
  if (!wamids.length) return replies;
  const { data, error } = await db.from("flow_inbound_uses").select("message_wamid").eq("account_id", accountId).in("use", forReminder ? ["destination", "other_flow"] : ["destination"]).in("message_wamid", wamids);
  if (error) return replies;
  const used = new Set((data as Array<{ message_wamid: string }> | null ?? []).map((u) => u.message_wamid));
  // Still waiting for the contact's turn, on its way to a destination flow. A read error keeps them.
  const waiting = await db.from("flow_inbound_queue").select("message_wamid").eq("account_id", accountId).eq("serves_destination", true).in("message_wamid", wamids);
  for (const row of (waiting.error ? [] : waiting.data as Array<{ message_wamid: string }> | null) ?? []) used.add(row.message_wamid);
  return replies.filter((r) => !r.message_id || !used.has(r.message_id));
}

/** A customer message so recent that it may not be classified yet: a timer about to judge "did they reply?" waits one pass. */
export const UNCLASSIFIED_WINDOW_MS = 30_000;
export async function hasFreshCustomerMessage(db: SupabaseClient, conversationId: string): Promise<boolean> {
  const { data, error } = await db.from("messages").select("id").eq("conversation_id", conversationId).eq("sender_type", "customer")
    .gte("created_at", new Date(Date.now() - UNCLASSIFIED_WINDOW_MS).toISOString()).limit(1);
  return !error && Boolean((data as unknown[] | null)?.length);
}

export const FOLLOW_UP_LANES = ["follow_up", "follow_up_pending"];

/** The seller's explicit «Detener seguimiento». Only follow-up runs; nothing is sent afterwards because no other state can send. */
export async function stopFollowUp(db: SupabaseClient, accountId: string, contactId: string): Promise<number> {
  const { data, error } = await db.from("flow_runs")
    .update({ status: "paused_by_agent", ended_at: new Date().toISOString(), end_reason: "followup_stopped", wait_until: null, wait_node_key: null, wait_claim_token: null, wait_claimed_at: null })
    .eq("account_id", accountId).eq("contact_id", contactId).eq("status", "active").in("lane", FOLLOW_UP_LANES).select("id");
  if (error) throw new Error("followup_stop_failed");
  return (data as unknown[] | null)?.length ?? 0;
}
