import type { SupabaseClient } from "@supabase/supabase-js";

import { takeContactTurn } from "./contact-turn";
import { claimContact, isContactBusy } from "./pass-registry";

/**
 * Messages waiting for the contact's turn (migration 20270213000000). Only contacts with a follow-up in progress ever queue: two
 * flows can want to send to them at once. The contact turn is the only lock: whoever holds it handles the queue, oldest first.
 * Nothing expires by time. A message is deleted once handled; one that keeps failing is kept as `review`, never dropped.
 */
export interface QueuedMessage {
  account_id: string;
  contact_id: string;
  message_wamid: string;
  input: unknown;
  /** The question this message would have answered when it arrived, if any. */
  answers_run_id: string | null;
  answers_node_key: string | null;
  serves_destination: boolean;
  attempts: number;
}

export const MAX_ATTEMPTS = 5;
const PER_PASS = 20;

export async function hasQueuedMessages(db: SupabaseClient, accountId: string, contactId: string): Promise<boolean> {
  const { data, error } = await db.from("flow_inbound_queue").select("message_wamid")
    .eq("account_id", accountId).eq("contact_id", contactId).eq("state", "pending").limit(1);
  return !error && Boolean((data as unknown[] | null)?.length);
}

/** False = not stored (no table, database error): the caller handles the message now, as before the queue. */
export async function enqueueMessage(db: SupabaseClient, row: Omit<QueuedMessage, "attempts">): Promise<boolean> {
  const { error } = await db.from("flow_inbound_queue").upsert({ ...row, state: "pending", attempts: 0 }, { onConflict: "account_id,message_wamid", ignoreDuplicates: true });
  if (error) console.error("[flows] message not queued:", error.code ?? "error");
  return !error;
}

/**
 * Handles the contact's queue unless somebody else is walking the contact (then that walker, or the next cron pass, will).
 * `handle` must throw when the message was not dealt with: it stays first in line.
 */
export async function drainContactQueue(
  db: SupabaseClient,
  accountId: string,
  contactId: string,
  handle: (message: QueuedMessage) => Promise<void>,
): Promise<number> {
  if (isContactBusy(accountId, contactId)) return 0;
  const release = claimContact(accountId, contactId);
  const turn = await takeContactTurn(db, accountId, contactId, false);
  let handled = 0;
  try {
    if (turn.busy) return 0;
    while (handled < PER_PASS) {
      const { data, error } = await db.from("flow_inbound_queue").select("*")
        .eq("account_id", accountId).eq("contact_id", contactId).eq("state", "pending").order("seq", { ascending: true }).limit(1);
      const next = (data as QueuedMessage[] | null)?.[0];
      if (error || !next || !(await turn.stillMine())) break;
      const attempts = next.attempts + 1;
      if (attempts > MAX_ATTEMPTS) {
        await db.from("flow_inbound_queue").update({ state: "review" }).eq("account_id", accountId).eq("message_wamid", next.message_wamid);
        console.error("[flows] queued message held for review after repeated failures");
        continue;
      }
      // Counted BEFORE handling: a process that dies here leaves the evidence that this message was already started once.
      const { error: countError } = await db.from("flow_inbound_queue").update({ attempts }).eq("account_id", accountId).eq("message_wamid", next.message_wamid);
      if (countError) break;
      try {
        await handle({ ...next, attempts });
      } catch (err) {
        console.error("[flows] queued message failed:", err instanceof Error ? err.message : "error");
        break;
      }
      const { error: deleteError } = await db.from("flow_inbound_queue").delete().eq("account_id", accountId).eq("message_wamid", next.message_wamid);
      if (deleteError) break;
      handled += 1;
    }
    return handled;
  } finally {
    release();
    await turn.release();
  }
}

/** Contacts with something waiting, for the cron pass. */
export async function contactsWithQueuedMessages(db: SupabaseClient, limit: number): Promise<Array<{ accountId: string; contactId: string }>> {
  const { data, error } = await db.from("flow_inbound_queue").select("account_id, contact_id").eq("state", "pending").order("seq", { ascending: true }).limit(200);
  if (error) return [];
  const seen = new Map<string, { accountId: string; contactId: string }>();
  for (const row of (data as Array<{ account_id: string; contact_id: string }> | null) ?? []) seen.set(`${row.account_id}:${row.contact_id}`, { accountId: row.account_id, contactId: row.contact_id });
  return [...seen.values()].slice(0, limit);
}
