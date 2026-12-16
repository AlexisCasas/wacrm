import type { SupabaseClient } from "@supabase/supabase-js";

/**
 * ROS-09A: a destination asked for while a product flow is still sending (see migration 20270204000000).
 *
 * This module only talks to the queue; the flow engine decides what a message selects and starts the flow. Off for every account
 * without an enabled settings row, and every read error counts as off (today's behaviour).
 */

export interface DeferredDestinationSettings {
  productFieldId: string;
  destinationFieldId: string;
}

export interface ClaimedDestination {
  id: string;
  conversation_id: string;
  source_run_id: string;
  target_flow_id: string;
  source_message_id: string;
}

export async function deferredDestinationSettings(db: SupabaseClient, accountId: string): Promise<DeferredDestinationSettings | null> {
  try {
    const { data, error } = await db
      .from("flow_deferred_destination_settings")
      .select("enabled, product_field_id, destination_field_id")
      .eq("account_id", accountId)
      .maybeSingle();
    const row = data as { enabled?: boolean; product_field_id?: string; destination_field_id?: string } | null;
    if (error || !row?.enabled || !row.product_field_id || !row.destination_field_id) return null;
    return { productFieldId: row.product_field_id, destinationFieldId: row.destination_field_id };
  } catch {
    return null;
  }
}

type NodeLike = { node_type: string; config: unknown };

const writesField = (nodes: Iterable<NodeLike>, fieldId: string) =>
  [...nodes].some((n) => n.node_type === "set_contact_field" && (n.config as { field?: unknown } | null)?.field === `custom:${fieldId}`);

/** A product flow records the product. */
export const isProductFlow = (nodes: Iterable<NodeLike>, s: DeferredDestinationSettings) => writesField(nodes, s.productFieldId);

/** A destination flow records the destination and does not record a product. */
export const isDestinationFlow = (nodes: Iterable<NodeLike>, s: DeferredDestinationSettings) => {
  const list = [...nodes];
  return writesField(list, s.destinationFieldId) && !writesField(list, s.productFieldId);
};

/** True when the request is on record (now or by an earlier delivery of the same message). */
export async function captureDestination(
  db: SupabaseClient,
  row: { accountId: string; contactId: string; conversationId: string; sourceRunId: string; messageId: string; targetFlowId: string },
): Promise<boolean> {
  const { error } = await db.from("flow_deferred_destinations").upsert(
    {
      account_id: row.accountId,
      contact_id: row.contactId,
      conversation_id: row.conversationId,
      source_run_id: row.sourceRunId,
      source_message_id: row.messageId,
      target_flow_id: row.targetFlowId,
    },
    { onConflict: "account_id,source_message_id", ignoreDuplicates: true },
  );
  if (error) console.error("[flows] deferred destination not recorded:", error.code ?? "error");
  return !error;
}

export async function claimDestination(db: SupabaseClient, accountId: string, contactId: string): Promise<ClaimedDestination | null> {
  const { data, error } = await db.rpc("flow_deferred_destination_claim", { p_account: accountId, p_contact: contactId });
  if (error) {
    console.error("[flows] deferred destination claim failed:", error.code ?? "error");
    return null;
  }
  return ((Array.isArray(data) ? data[0] : data) as ClaimedDestination | null | undefined) ?? null;
}

/** Only a claim is ever closed: a row already reconciled by another worker is left as it is. */
export async function settleDestination(
  db: SupabaseClient,
  id: string,
  outcome: { status: "started"; runId: string } | { status: "skipped"; reason: string } | { status: "pending" },
): Promise<void> {
  const { error } = await db
    .from("flow_deferred_destinations")
    .update({
      status: outcome.status,
      reason: outcome.status === "skipped" ? outcome.reason : null,
      destination_run_id: outcome.status === "started" ? outcome.runId : null,
      claimed_at: null,
      updated_at: new Date().toISOString(),
    })
    .eq("id", id)
    .eq("status", "claimed");
  if (error) console.error("[flows] deferred destination not settled:", error.code ?? "error");
}

/** Contacts with an open request, oldest first (recovery pass for requests the inline path could not serve). */
export async function openDestinationContacts(db: SupabaseClient, limit: number): Promise<Array<{ accountId: string; contactId: string }>> {
  const { data, error } = await db
    .from("flow_deferred_destinations")
    .select("account_id, contact_id")
    .in("status", ["pending", "claimed"])
    .order("created_at", { ascending: true })
    .limit(limit * 4);
  if (error || !Array.isArray(data)) return [];
  const seen = new Map<string, { accountId: string; contactId: string }>();
  for (const r of data as Array<{ account_id: string; contact_id: string }>) {
    seen.set(`${r.account_id}:${r.contact_id}`, { accountId: r.account_id, contactId: r.contact_id });
  }
  return [...seen.values()].slice(0, limit);
}
