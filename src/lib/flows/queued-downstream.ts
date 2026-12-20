import type { QueuedDownstream } from "./types";

/**
 * The stages after the flows, for a message that waited its turn and that no flow used. The same calls, with the same conditions,
 * the webhook makes for a message that did not wait. Relationship triggers (new contact, first message) already ran on arrival.
 * Imported on demand: the automation and AI engines are not part of the flow runner.
 */
export async function runQueuedAutomations(accountId: string, contactId: string, down: QueuedDownstream): Promise<void> {
  if (!down.automations) return;
  const { runAutomationsForTrigger } = await import("@/lib/automations/engine");
  const triggers = ["new_message_received", "keyword_match", ...(down.interactiveReplyId ? ["interactive_reply" as const] : [])] as const;
  for (const triggerType of triggers) {
    await runAutomationsForTrigger({
      accountId, triggerType, contactId,
      context: { message_text: down.text, conversation_id: down.conversationId, interactive_reply_id: down.interactiveReplyId ?? undefined },
    }).catch((err) => console.error("[automations] dispatch failed:", err instanceof Error ? err.message : "error"));
  }
}

export async function runQueuedAiReply(accountId: string, contactId: string, down: QueuedDownstream): Promise<void> {
  if (!down.ai || down.interactiveReplyId || !down.text.trim()) return;
  const { dispatchInboundToAiReply } = await import("@/lib/ai/auto-reply");
  await dispatchInboundToAiReply({
    accountId, contactId, conversationId: down.conversationId, configOwnerUserId: down.configOwnerUserId,
    ...(down.ai.suppressWhenAutomationsActive ? {} : { suppressWhenAutomationsActive: false }),
  });
}
