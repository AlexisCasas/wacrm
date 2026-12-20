import { StageFailedSafeError, StageUncertainError } from "./stage-result";
import type { SupabaseClient } from "@supabase/supabase-js";

import { takeContactTurn } from "./contact-turn";
import { claimContact, isContactBusy } from "./pass-registry";
import type { QueuedDownstream } from "./types";

/**
 * Messages waiting for the contact's turn (migrations 20270213000000 and 20270214000000). Only follow-up lane accounts queue. The
 * contact turn is the only lock: whoever holds it handles the queue, oldest first.
 *
 * A message goes through `flows`; if no flow used it, through `automations` and `ai`, as it would have without waiting. Each stage
 * is marked started before it runs and left behind after: a stage found started was cut by a crash, and because it may have sent
 * something it is never run again blindly. Nothing expires by time and nothing is dropped: what cannot be decided is `review`.
 */
export type QueueStage = "flows" | "automations" | "ai";
export interface QueuedMessage {
  account_id: string;
  contact_id: string;
  message_wamid: string;
  input: unknown;
  /** The question this message would have answered when it arrived, if any. */
  answers_run_id: string | null;
  answers_node_key: string | null;
  serves_destination: boolean;
  downstream: QueuedDownstream | null;
  stage: QueueStage;
  stage_started: boolean;
  attempts: number;
}

export interface QueueStages {
  /** False while the account's lane configuration cannot be read: the queue waits and no attempt is spent. */
  ready?(): Promise<boolean>;
  /** True when a flow used the message. Throws when it was not dealt with. */
  flows(message: QueuedMessage): Promise<boolean>;
  /** Asked only for a flows stage cut by a crash: was the message used, not touched at all, or can it not be told? */
  flowsEvidence(message: QueuedMessage): Promise<"used" | "untouched" | "unknown">;
  automations(message: QueuedMessage): Promise<void>;
  ai(message: QueuedMessage): Promise<void>;
}

export const MAX_ATTEMPTS = 5;
export const TOMBSTONE_DAYS = 7;
const PER_PASS = 20;

export async function hasQueuedMessages(db: SupabaseClient, accountId: string, contactId: string): Promise<boolean> {
  const { data, error } = await db.from("flow_inbound_queue").select("message_wamid")
    .eq("account_id", accountId).eq("contact_id", contactId).eq("state", "pending").limit(1);
  return !error && Boolean((data as unknown[] | null)?.length);
}

/** Waiting, held or already handled: any of them means this delivery must not be handled again. */
export async function wasQueued(db: SupabaseClient, accountId: string, wamid: string): Promise<boolean> {
  const { data, error } = await db.from("flow_inbound_queue").select("message_wamid").eq("account_id", accountId).eq("message_wamid", wamid).limit(1);
  return !error && Boolean((data as unknown[] | null)?.length);
}

/** False = not stored (no table, database error). */
export async function enqueueMessage(
  db: SupabaseClient,
  row: Pick<QueuedMessage, "account_id" | "contact_id" | "message_wamid" | "input" | "answers_run_id" | "answers_node_key" | "serves_destination" | "downstream">,
): Promise<boolean> {
  const { error } = await db.from("flow_inbound_queue").upsert({ ...row, state: "pending", stage: "flows", stage_started: false, attempts: 0 }, { onConflict: "account_id,message_wamid", ignoreDuplicates: true });
  if (error) console.error("[flows] message not queued:", error.code ?? "error");
  return !error;
}

/**
 * Handles the contact's queue unless somebody else is walking the contact or the turn cannot be proven (then that walker, or the
 * next cron pass, will). A stage that throws leaves the message first in line.
 */
export async function drainContactQueue(db: SupabaseClient, accountId: string, contactId: string, stages: QueueStages): Promise<number> {
  if (isContactBusy(accountId, contactId)) return 0;
  const release = claimContact(accountId, contactId);
  const turn = await takeContactTurn(db, accountId, contactId, false);
  let handled = 0;
  try {
    if (turn.busy || !turn.proven || (stages.ready && !(await stages.ready()))) return 0;
    const set = async (wamid: string, patch: Record<string, unknown>) => {
      const { error } = await db.from("flow_inbound_queue").update(patch).eq("account_id", accountId).eq("message_wamid", wamid);
      if (error) throw new Error("queue_write_failed");
    };
    const done = (wamid: string) => set(wamid, { state: "done", done_at: new Date().toISOString(), input: {}, downstream: null, stage_started: false });
    const review = async (wamid: string, reason: string) => {
      await set(wamid, { state: "review", review_reason: reason });
      console.error("[flows] queued message held for review:", reason);
    };

    while (handled < PER_PASS) {
      const { data, error } = await db.from("flow_inbound_queue").select("*")
        .eq("account_id", accountId).eq("contact_id", contactId).eq("state", "pending").order("seq", { ascending: true }).limit(1);
      const next = (data as QueuedMessage[] | null)?.[0];
      if (error || !next || !(await turn.stillMine())) break;
      const id = next.message_wamid;
      let stage: QueueStage = next.stage;
      try {
        const attempts = next.attempts + 1;
        if (attempts > MAX_ATTEMPTS) { await review(id, "attempts_exhausted"); continue; }
        // Counted BEFORE handling: a process that dies here still leaves the attempt on record.
        await set(id, { attempts });

        if (next.stage_started) {
          if (stage !== "flows") { await review(id, `${stage}_outcome_unknown`); continue; }
          const evidence = await stages.flowsEvidence(next);
          if (evidence === "used") { await done(id); handled += 1; continue; }
          if (evidence === "unknown") { await review(id, "flows_outcome_unknown"); continue; }
        }
        if (stage === "flows") {
          await set(id, { stage_started: true });
          if ((await stages.flows(next)) || !next.downstream) { await done(id); handled += 1; continue; }
          stage = "automations";
          await set(id, { stage, stage_started: false });
        }
        if (stage === "automations") {
          await set(id, { stage_started: true });
          await stages.automations(next);
          stage = "ai";
          await set(id, { stage, stage_started: false });
        }
        await set(id, { stage_started: true });
        await stages.ai(next);
        await done(id);
        handled += 1;
      } catch (err) {
        console.error("[flows] queued message failed:", err instanceof Error ? err.message : "error");
        // Cut after an effect may have happened: held with everything it carries, never repeated blindly.
        if (err instanceof StageUncertainError) {
          await review(id, `${stage}_outcome_unknown`).catch(() => undefined);
          continue;
        }
        // Failed before any effect: the stage is not "started" any more, so the next pass runs it again (counted, then held).
        if (err instanceof StageFailedSafeError) await set(id, { stage_started: false }).catch(() => undefined);
        break;
      }
    }
    return handled;
  } finally {
    release();
    await turn.release();
  }
}

/** Contacts with something waiting, for the cron pass. Also forgets old tombstones. */
export async function contactsWithQueuedMessages(db: SupabaseClient, limit: number): Promise<Array<{ accountId: string; contactId: string }>> {
  const { data, error } = await db.from("flow_inbound_queue").select("account_id, contact_id").eq("state", "pending").order("seq", { ascending: true }).limit(200);
  if (error) return [];
  await db.from("flow_inbound_queue").delete().eq("state", "done").lt("done_at", new Date(Date.now() - TOMBSTONE_DAYS * 86_400_000).toISOString());
  const seen = new Map<string, { accountId: string; contactId: string }>();
  for (const row of (data as Array<{ account_id: string; contact_id: string }> | null) ?? []) seen.set(`${row.account_id}:${row.contact_id}`, { accountId: row.account_id, contactId: row.contact_id });
  return [...seen.values()].slice(0, limit);
}
