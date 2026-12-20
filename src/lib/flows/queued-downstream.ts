import type { QueuedDownstream } from "./types";
import { StageFailedSafeError, StageUncertainError, type StageResult } from "./stage-result";

/**
 * The stages after the flows, for a message that waited its turn and that no flow used. The same calls, with the same conditions,
 * the webhook makes for a message that did not wait. Relationship triggers (new contact, first message) already ran on arrival.
 * Imported on demand: the automation and AI engines are not part of the flow runner.
 */
export async function runQueuedAutomations(accountId: string, contactId: string, down: QueuedDownstream): Promise<void> {
  if (!down.automations) return;
  const { runAutomationsForTrigger } = await import("@/lib/automations/engine");
  const triggers = ["new_message_received", "keyword_match", ...(down.interactiveReplyId ? ["interactive_reply" as const] : [])] as const;
  let ran = false;
  for (const triggerType of triggers) {
    const result: StageResult = await runAutomationsForTrigger({
      accountId, triggerType, contactId,
      context: { message_text: down.text, conversation_id: down.conversationId, interactive_reply_id: down.interactiveReplyId ?? undefined },
    }).catch((err) => { console.error("[automations] dispatch failed:", err instanceof Error ? err.message : "error"); return "uncertain" as const; });
    if (result === "uncertain") throw new StageUncertainError();
    // An earlier trigger may already have run something: repeating the stage would repeat it. Only a first, effect-free failure may retry.
    if (result === "failed_safe") throw ran ? new StageUncertainError() : new StageFailedSafeError();
    if (result === "ok") ran = true;
  }
}

export async function runQueuedAiReply(accountId: string, contactId: string, down: QueuedDownstream): Promise<void> {
  if (!down.ai || down.interactiveReplyId || !down.text.trim()) return;
  const { dispatchInboundToAiReply } = await import("@/lib/ai/auto-reply");
  const result = await dispatchInboundToAiReply({
    accountId, contactId, conversationId: down.conversationId, configOwnerUserId: down.configOwnerUserId,
    ...(down.ai.suppressWhenAutomationsActive ? {} : { suppressWhenAutomationsActive: false }),
  });
  if (result === "uncertain") throw new StageUncertainError();
  if (result === "failed_safe") throw new StageFailedSafeError();
}
