/**
 * Flow runner.
 *
 * The single entry point `dispatchInboundToFlows` is called by the
 * WhatsApp webhook on every inbound message *for an account that has
 * opted into the Flows beta*. It decides whether the message belongs
 * to an active conversation flow (advance it) or matches the entry
 * trigger of an active flow (start a new run) — and reports back to
 * the webhook so the webhook knows whether to also fire automations.
 *
 * Architecture in a sentence: the runner walks the customer through
 * a DB-stored node graph, suspending only at nodes that need
 * customer input. Each tap or text reply wakes it back up.
 *
 * What lives here vs elsewhere:
 *   - Pure decision logic (which button matched, where to advance to,
 *     when to fallback) — here.
 *   - DB shape (table reads/writes) — here.
 *   - Meta API calls — `meta-send.ts` (engineSendInteractive*).
 *   - Policy resolution (reprompt vs handoff vs end) — `fallback.ts`.
 *   - Type definitions — `types.ts`.
 *
 * Concurrency model:
 *   - Idempotency on `meta_message_id`: the runner refuses to advance
 *     an active run twice for the same Meta message — protects against
 *     Meta's retries.
 *   - Optimistic UPDATE with `current_node_key` precondition: two
 *     simultaneous taps for the same run collide at the DB layer; the
 *     second is a no-op.
 *   - Partial unique index `idx_one_active_run_per_contact`: two
 *     simultaneous starts for the same contact collide; the second
 *     INSERT raises 23505 and the runner catches & exits.
 */

import { LEGACY_IMPORT_TOKEN, renderTemplate } from "@/lib/variables";
import { supabaseAdmin } from "./admin-client";
import { describeSendError } from "@/lib/whatsapp/send-error-diagnostics";
import { retryOn503 } from "@/lib/supabase/transient-retry";
import {
  engineSendInteractiveButtons,
  engineSendInteractiveList,
  engineSendMedia,
  engineSendText,
} from "./meta-send";
import { decideFallback, resolveFallbackPolicy } from "./fallback";
import { LANE_COUNT, laneOf, splitByLane, type ActiveRuns } from "./lanes";
import { followUpConfig, laneState, hasFreshCustomerMessage, recordDestinationUse, repliesAboutTheProduct, sameProduct, type FollowUpConfig } from "./lanes-behaviour";
import { isMarked, paymentReminderFlows } from "./followup-roles";
import { createPassGuard, type PassVerdict } from "./pass-guard";
import { claimContact, isContactBusy } from "./pass-registry";
import { takeContactTurn, type ContactTurn } from "./contact-turn";
import { contactsWithQueuedMessages, drainContactQueue, enqueueMessage, hasQueuedMessages, wasQueued, type QueuedMessage, type QueueStages } from "./inbound-queue";
import { runQueuedAiReply, runQueuedAutomations } from "./queued-downstream";
import { assessLateReply, claimExpiredRun, isLateReplyRecoveryEnabled, promptVersionEvidence, releaseExpiredRun } from "./late-reply";
import { pickEntryFlow, wordMatchSpecificity } from "./keyword-match";
import { keywordAutomationsPausedFailClosed } from "@/lib/contacts/automation-pause";
import {
  captureDestination,
  claimDestination,
  deferredDestinationSettings,
  isDestinationFlow,
  isProductFlow,
  openDestinationContacts,
  settleDestination,
} from "./deferred-destination";
import { addContactTagAndDispatch } from "@/lib/contacts/tag-events";
import { removeContactTag } from "@/lib/contacts/tag-write";
import { isCustomConditionEnabledForAccount } from "@/lib/flows/custom-condition-capability";
import { isCompoundConditionEnabledForAccount } from "@/lib/flows/compound-condition-capability";
import { readConditionConfig } from "@/lib/flows/condition-rules";
import { isDurableWaitExecutionEnabledForAccount } from "@/lib/flows/durable-wait-capability";
import { computeResumeAt, durableWaitSeconds, isDurableWaitConfig } from "@/lib/flows/durable-wait";
import { NATIVE_CONTACT_CONDITION_FIELDS } from "@/lib/flows/condition-references";
import { randomUUID } from "node:crypto";
import { paymentPendingExpiry } from "@/lib/inbox/payment-pending";
import {
  CUSTOMER_ACTIVITY_SUBJECT,
  INHERITED_REFERENCE_KEY,
  MAX_PRE_EXISTING_IDS,
  REPLIED_AFTER_REFERENCE_OPERATOR,
  REPLY_GUARD_VARS_KEY,
  type SendReference,
  floorToSecondIso,
  isCustomerReplyConditionEnabledForAccount,
  parseReferenceObject,
  parseSendReference,
  referenceKey,
  referencedSendKeys,
  withSendReference,
} from "@/lib/flows/customer-reply-condition";
import { isSubflowExecutionEnabledForAccount, type OnCustomerReply } from "@/lib/flows/subflow-execution-capability";
import { AutomatedSendStoppedError, ContactBlockedError } from "@/lib/contacts/blocking";
import { BsuidSendBlockedError, ContactRecipientUnavailableError, resolveContactTarget } from "@/lib/whatsapp/recipient";
import { executeSendProductAudios } from "@/lib/flows/product-audios";
import {
  type CollectInputNodeConfig,
  type ConditionNodeConfig,
  type CompoundConditionNodeConfig,
  type ConditionRule,
  type DelayNodeConfig,
  type DispatchInboundInput,
  type EndNodeConfig,
  type ExecuteFlowNodeConfig,
  type DispatchInboundResult,
  type FlowNodeRow,
  type FlowRow,
  type FlowRunRow,
  type ParsedInbound,
  type SendButtonsNodeConfig,
  type SendListNodeConfig,
  type SendMediaNodeConfig,
  type SendMessageNodeConfig,
  type SetContactFieldNodeConfig,
  type SetTagNodeConfig,
  type StartNodeConfig,
  type KeywordTriggerConfig,
} from "./types";

// ============================================================
// Pure helpers — extracted so engine.test.ts can exercise them
// without a Supabase / Meta mock.
// ============================================================

/**
 * Given a node + the customer's reply_id, return the next_node_key
 * to advance to, or `null` if no option matches.
 */
export function matchReplyId(
  node: { node_type: string; config: Record<string, unknown> },
  reply_id: string,
): string | null {
  if (node.node_type === "send_buttons") {
    const cfg = node.config as unknown as SendButtonsNodeConfig;
    const hit = cfg.buttons?.find((b) => b.reply_id === reply_id);
    return hit?.next_node_key ?? null;
  }
  if (node.node_type === "send_list") {
    const cfg = node.config as unknown as SendListNodeConfig;
    for (const section of cfg.sections ?? []) {
      const hit = section.rows?.find((r) => r.reply_id === reply_id);
      if (hit) return hit.next_node_key;
    }
    return null;
  }
  return null;
}

/**
 * Case-insensitive contains/exact match against a list of keywords.
 * Used by the trigger evaluator. Stable enough that the v3 builder
 * UI can preview matches by passing canned strings.
 */
export function matchesKeywordTrigger(
  text: string,
  cfg: KeywordTriggerConfig,
): boolean {
  if (!text || !cfg.keywords?.length) return false;
  if (cfg.match_type === "word") return wordMatchSpecificity(text, cfg) !== null;
  const matchType = cfg.match_type ?? "contains";
  const haystack = cfg.case_sensitive ? text : text.toLowerCase();
  for (const raw of cfg.keywords) {
    if (!raw) continue;
    const needle = cfg.case_sensitive ? raw : raw.toLowerCase();
    if (matchType === "exact" ? haystack === needle : haystack.includes(needle)) {
      return true;
    }
  }
  return false;
}

/**
 * The strings an inbound message offers to a flow's *entry* trigger.
 *
 * Typed text offers itself. A button / list tap offers two: the visible
 * title — what the customer would have typed had the button not been
 * there — and the stable reply_id, because the automation engine's
 * `interactive_reply` trigger routes on the id, so an author moving a
 * menu into a flow reaches for the same value.
 *
 * Matching the id does mean a keyword that happens to be a substring of
 * an id can fire (ids are author-controlled slugs, defaulting to
 * `btn_1`). That is the same substring semantic keyword triggers
 * already have for typed text, and the alternative — ignoring the id —
 * silently breaks the author who keyed on it.
 */
export function entryTriggerTexts(message: ParsedInbound): string[] {
  if (message.kind === "text") return [message.text];
  return [...new Set([message.reply_title, message.reply_id])].filter(
    (v): v is string => Boolean(v && v.trim()),
  );
}

/** Nodes that advance to a next_node_key without waiting for input. */
export function isAutoAdvancing(node_type: string): boolean {
  return (
    node_type === "start" ||
    node_type === "send_message" ||
    node_type === "send_media" ||
    node_type === "condition" ||
    node_type === "set_tag" ||
    node_type === "delay" ||
    node_type === "set_contact_field"
  );
}

/** Nodes that send a prompt and suspend awaiting a customer reply. */
export function isSuspending(node_type: string): boolean {
  return (
    node_type === "send_buttons" ||
    node_type === "send_list" ||
    node_type === "collect_input"
  );
}

/** Nodes that end the run. */
export function isTerminal(node_type: string): boolean {
  return node_type === "handoff" || node_type === "end";
}

/**
 * Evaluate a `condition` node's predicate against the current run
 * state. Exported pure for unit testing — the engine wraps it with a
 * DB lookup for `tag` / `contact_field` subjects.
 */
export function evaluateConditionPredicate(args: {
  operator: ConditionNodeConfig["operator"];
  /**
   * Resolved value of the subject. `undefined` means the subject is
   * absent (no var with that key / no such tag / contact field is
   * null). Pure function: caller does the DB lookup.
   */
  subjectValue: string | undefined;
  /** The configured comparison value, when applicable. */
  configValue: string | undefined;
  /** Default true: exact text match, as before the option existed. Only `false` ignores case. */
  caseSensitive?: boolean;
}): boolean {
  const fold = (v: string) => (args.caseSensitive === false ? v.toLowerCase() : v);
  const expected = fold(args.configValue ?? "");
  switch (args.operator) {
    case "present":
      return args.subjectValue !== undefined && args.subjectValue !== "";
    case "absent":
      return args.subjectValue === undefined || args.subjectValue === "";
    case "equals":
      if (args.subjectValue === undefined) return false;
      return fold(args.subjectValue) === expected;
    case "contains":
      if (args.subjectValue === undefined) return false;
      return fold(args.subjectValue).includes(expected);
    // Negative and prefix operators. An absent or empty subject is UNKNOWN, not "a different value":
    // all three answer false so that "not SAFARI" never silently claims knowledge of an unset field.
    // Route unknown values with `absent` instead.
    case "not_equals":
      if (args.subjectValue === undefined || args.subjectValue === "") return false;
      return fold(args.subjectValue) !== expected;
    case "not_contains":
      if (args.subjectValue === undefined || args.subjectValue === "") return false;
      return !fold(args.subjectValue).includes(expected);
    case "starts_with":
      if (args.subjectValue === undefined || args.subjectValue === "") return false;
      return fold(args.subjectValue).startsWith(expected);
    default:
      // `replied_after_reference` is decided by `customerRepliedAfterReference` (a DB question), never here. Fail closed.
      return false;
  }
}

// ============================================================
// DB I/O — wrapped in tiny helpers so the dispatch flow stays
// readable. Errors surface as thrown — the entry point catches.
// ============================================================

type AdminClient = ReturnType<typeof supabaseAdmin>;

async function loadActiveRunsForContact(
  db: AdminClient,
  accountId: string,
  contactId: string,
): Promise<ActiveRuns> {
  // The partial unique index `idx_one_active_run_per_contact` was
  // rebuilt in migration 017 over `(account_id, contact_id)` — so
  // "two active runs for one contact in one account" is impossible
  // by design. But a future migration glitch or manual SQL could
  // create one, and .maybeSingle() throws on >1 row — which would
  // kill dispatch for that contact's webhook entirely. .limit(1) is
  // forgiving: pick the newest, let the cron sweep clean up the
  // stale one.
  const { data, error } = await db
    .from("flow_runs")
    .select("*")
    .eq("account_id", accountId)
    .eq("contact_id", contactId)
    .eq("status", "active")
    .order("started_at", { ascending: false })
    .limit(LANE_COUNT);
  if (error) {
    console.error("[flows] loadActiveRunForContact error:", error.message);
    return { main: null, followUp: null, reminder: null };
  }
  return splitByLane((data as FlowRunRow[] | null) ?? []);
}

async function loadActiveRunForContact(db: AdminClient, accountId: string, contactId: string): Promise<FlowRunRow | null> {
  return (await loadActiveRunsForContact(db, accountId, contactId)).main;
}

async function loadFlow(
  db: AdminClient,
  flowId: string,
): Promise<FlowRow | null> {
  const { data, error } = await db
    .from("flows")
    .select("*")
    .eq("id", flowId)
    .maybeSingle();
  if (error) {
    console.error("[flows] loadFlow error:", error.message);
    return null;
  }
  return (data as FlowRow | null) ?? null;
}

/**
 * Load every node of a flow in one round trip and key them by
 * `node_key`. The advance loop is then in-memory — a 5-node
 * auto-advancing chain costs one SELECT, not five.
 *
 * Returns an empty map on error so the caller can still dispatch
 * cleanly (every subsequent .get() returns undefined → the run
 * fails with node_not_found, same as the old per-node lookup).
 */
async function loadAllNodes(
  db: AdminClient,
  flowId: string,
): Promise<Map<string, FlowNodeRow>> {
  const { data, error } = await db
    .from("flow_nodes")
    .select("*")
    .eq("flow_id", flowId);
  if (error) {
    console.error("[flows] loadAllNodes error:", error.message);
    return new Map();
  }
  const map = new Map<string, FlowNodeRow>();
  for (const row of (data ?? []) as FlowNodeRow[]) {
    map.set(row.node_key, row);
  }
  return map;
}

async function logEvent(
  db: AdminClient,
  flowRunId: string,
  event_type:
    | "started"
    | "node_entered"
    | "message_sent"
    | "reply_received"
    | "fallback_fired"
    | "handoff"
    | "timeout"
    | "error"
    | "completed",
  node_key: string | null,
  payload: Record<string, unknown> = {},
): Promise<void> {
  const { error } = await db.from("flow_run_events").insert({
    flow_run_id: flowRunId,
    event_type,
    node_key,
    payload,
  });
  if (error) {
    // Logging failure is non-fatal — surface but don't throw.
    console.error("[flows] logEvent error:", error.message);
  }
}

/**
 * Idempotency check — has a `reply_received` event with this Meta
 * message_id already been recorded for any of the contact's flow
 * runs? If yes, the inbound is a duplicate (Meta retry) and we
 * exit without re-advancing.
 *
 * Implementation note: scoped to runs belonging to this user/contact
 * so the lookup is cheap (the index on flow_run_events(flow_run_id,
 * event_type) plus the small set of runs per contact).
 */
async function isDuplicateInbound(
  db: AdminClient,
  accountId: string,
  contactId: string,
  metaMessageId: string,
): Promise<boolean> {
  // Fetch ALL run ids for this contact in this account (active +
  // historical). Bounded by how many flows the customer has been
  // through — small.
  const { data: runs } = await db
    .from("flow_runs")
    .select("id")
    .eq("account_id", accountId)
    .eq("contact_id", contactId);
  if (!runs?.length) return false;
  const runIds = runs.map((r) => (r as { id: string }).id);

  const { count } = await db
    .from("flow_run_events")
    .select("id", { count: "exact", head: true })
    .in("flow_run_id", runIds)
    .eq("event_type", "reply_received")
    .filter("payload->>meta_message_id", "eq", metaMessageId);
  return (count ?? 0) > 0;
}

async function findEntryFlow(
  db: AdminClient,
  accountId: string,
  message: ParsedInbound,
  isFirstInbound: boolean,
  restrictToFlowIds?: string[],
  // The contact paused keyword automations: flows started BY A KEYWORD are not offered. Other automatic entries (first inbound message) are not keyword-driven and stay.
  excludeKeywordFlows = false,
): Promise<FlowRow | null> {
  // A tap used to be rejected outright here, on the reasoning that
  // interactive replies are responses to existing prompts. That holds
  // only while a prompt is outstanding — and this function runs solely
  // when the contact has NO active run, so there is nothing the tap
  // could be answering. What it actually blocked was issue #490: an
  // *automation* sends the buttons, the customer taps one, and the flow
  // whose keyword matches that button never starts. Retyping the label
  // by hand worked, which is the tell — same words, different envelope.
  const candidates = entryTriggerTexts(message);

  // Pull all active flows for this account. Active set is bounded
  // (the builder discourages double-trigger overlap; partial index
  // makes the lookup index-supported).
  const { data: flows, error } = await db
    .from("flows")
    .select("*")
    .eq("account_id", accountId)
    .eq("status", "active")
    .order("created_at", { ascending: true });
  if (error || !flows) return null;

  // BSUID contacts (no phone) may only be offered the flows the database authorizes for them; every other flow behaves as if absent.
  const typed = (flows as FlowRow[]).filter(
    (f) => (!restrictToFlowIds || restrictToFlowIds.includes(f.id)) && !(excludeKeywordFlows && f.trigger_type === "keyword"),
  );
  // Non-`word` flows first, in creation order, exactly as before; `word` flows only compete when none of them matched (see pickEntryFlow).
  const pick = pickEntryFlow(typed, candidates, isFirstInbound, matchesKeywordTrigger);
  if (pick.kind === "ambiguous") {
    // Not an error: two regional flows are equally specific for this message. Nothing starts and a person answers from the Inbox.
    console.warn("[flows] ambiguous word match, no flow started:", pick.flow_ids.join(","));
    return null;
  }
  return pick.kind === "flow" ? pick.flow : null;
}

// ============================================================
// Node executors — each handles ONE node type. send_buttons and
// send_list also persist `last_prompt_message_id` so the inbox
// thread can quote the prompt the customer is replying to.
// ============================================================

/**
 * Buttons and lists are sent outside the try/catch the other send nodes have, so a failed send used to leave no trace at all: the run
 * stayed active with neither a message_sent nor an error event. This records the failure as evidence and rethrows, so the historic
 * control flow is unchanged (the caller still sees the exception; nothing is retried here).
 */
async function withInteractiveSendEvidence<T>(db: AdminClient, run: FlowRunRow, node: FlowNodeRow, send: () => Promise<T>): Promise<T> {
  const sendStartedAt = Date.now();
  try {
    return await send();
  } catch (err) {
    if (!(err instanceof ContactBlockedError)) {
      await logEvent(db, run.id, "error", node.node_key, {
        reason: "send_interactive_failed",
        node_type: node.node_type,
        detail: err instanceof Error ? err.message : String(err),
        diag: describeSendError(err, sendStartedAt),
      });
    }
    throw err;
  }
}

async function sendButtonsAndSuspend(
  db: AdminClient,
  run: FlowRunRow,
  node: FlowNodeRow,
): Promise<{ outcome: "advanced"; node_key: string }> {
  const cfg = node.config as unknown as SendButtonsNodeConfig;
  const { whatsapp_message_id, recipient_kind } = await withInteractiveSendEvidence(db, run, node, () => engineSendInteractiveButtons({
    accountId: run.account_id,
    userId: run.user_id,
    conversationId: run.conversation_id!,
    contactId: run.contact_id!,
    flowRunId: run.id,
    bodyText: cfg.text,
    headerText: cfg.header_text,
    footerText: cfg.footer_text,
    buttons: cfg.buttons.map((b) => ({ id: b.reply_id, title: b.title })),
  }));
  await logEvent(db, run.id, "message_sent", node.node_key, {
    node_type: "send_buttons",
    whatsapp_message_id,
    ...(await promptVersionEvidence(db, run.account_id, currentFlowIdOf(run))),
    ...(recipient_kind ? { recipient_kind } : {}),
  });
  // Look up our internal message id so we can stash it on the run.
  // Cheap — indexed on `messages.message_id`.
  const { data: msg } = await db
    .from("messages")
    .select("id")
    .eq("message_id", whatsapp_message_id)
    .maybeSingle();
  await db
    .from("flow_runs")
    .update({
      last_prompt_message_id: (msg as { id: string } | null)?.id ?? null,
    })
    .eq("id", run.id);
  return { outcome: "advanced", node_key: node.node_key };
}

async function sendListAndSuspend(
  db: AdminClient,
  run: FlowRunRow,
  node: FlowNodeRow,
): Promise<{ outcome: "advanced"; node_key: string }> {
  const cfg = node.config as unknown as SendListNodeConfig;
  const { whatsapp_message_id, recipient_kind } = await withInteractiveSendEvidence(db, run, node, () => engineSendInteractiveList({
    accountId: run.account_id,
    userId: run.user_id,
    conversationId: run.conversation_id!,
    contactId: run.contact_id!,
    flowRunId: run.id,
    bodyText: cfg.text,
    buttonLabel: cfg.button_label,
    headerText: cfg.header_text,
    footerText: cfg.footer_text,
    sections: cfg.sections.map((s) => ({
      title: s.title,
      rows: s.rows.map((r) => ({
        id: r.reply_id,
        title: r.title,
        description: r.description,
      })),
    })),
  }));
  await logEvent(db, run.id, "message_sent", node.node_key, {
    node_type: "send_list",
    whatsapp_message_id,
    ...(await promptVersionEvidence(db, run.account_id, currentFlowIdOf(run))),
    ...(recipient_kind ? { recipient_kind } : {}),
  });
  const { data: msg } = await db
    .from("messages")
    .select("id")
    .eq("message_id", whatsapp_message_id)
    .maybeSingle();
  await db
    .from("flow_runs")
    .update({
      last_prompt_message_id: (msg as { id: string } | null)?.id ?? null,
    })
    .eq("id", run.id);
  return { outcome: "advanced", node_key: node.node_key };
}

/** Hand the conversation to a person. A lost write leaves a customer waiting with nobody told, so a gateway 503 is retried and a failure logged. */
async function updateHandoffConversation(db: AdminClient, conversationId: string, update: Record<string, unknown>): Promise<void> {
  const { result } = await retryOn503("flows.handoff_conversation", () => db.from("conversations").update(update).eq("id", conversationId));
  if (result?.error) console.error("[flows] handoff conversation update failed:", result.error.message);
}

async function executeHandoff(
  db: AdminClient,
  run: FlowRunRow,
  node: FlowNodeRow,
): Promise<void> {
  const cfg = node.config as { assign_to?: string; note?: string };
  const convUpdate: Record<string, unknown> = {
    status: "pending",
    updated_at: new Date().toISOString(),
  };
  if (cfg.assign_to) convUpdate.assigned_agent_id = cfg.assign_to;
  if (run.conversation_id) {
    await updateHandoffConversation(db, run.conversation_id, convUpdate);
  }
  await logEvent(db, run.id, "handoff", node.node_key, {
    note: cfg.note ?? null,
    assigned_to: cfg.assign_to ?? null,
  });
  await endRun(db, run.id, "handed_off", "handoff_node");
}

/** The flow the run is inside right now: the callee while a subflow is running, the root flow otherwise. */
function currentFlowIdOf(run: FlowRunRow): string {
  return run.current_flow_id ?? run.flow_id;
}

/** Strict variant of logEvent: callers that must not go on without the evidence (send intent, spontaneous replies) need to know. */
async function logEventStrict(
  db: AdminClient,
  flowRunId: string,
  event_type: "node_entered" | "reply_received" | "error",
  node_key: string | null,
  payload: Record<string, unknown>,
): Promise<boolean> {
  const { error } = await db.from("flow_run_events").insert({ flow_run_id: flowRunId, event_type, node_key, payload });
  if (error) console.error("[flows] strict event failed:", error.message);
  return !error;
}

/** Conversations of the run's contact inside the run's account (one today: idx_conversations_account_contact). */
async function contactConversationIds(db: AdminClient, run: FlowRunRow): Promise<string[]> {
  if (!run.contact_id) throw new Error("customer_reply_contact_missing");
  const { data, error } = await db.from("conversations").select("id").eq("account_id", run.account_id).eq("contact_id", run.contact_id);
  if (error) throw new Error("customer_reply_conversation_lookup_failed");
  return ((data ?? []) as Array<{ id: string }>).map((row) => row.id);
}

/**
 * P7: did the customer write after the reference send? One question, no text comparison.
 *
 * Fails CLOSED (throws, so the caller ends the run WITHOUT sending anything) when: the account is not enabled, the reference is
 * missing / corrupt / not from this contact's conversations, or any query fails.
 *
 * Tenancy: the contact's conversations in the run's account; the reference message must live in one of them. Only
 * `sender_type = 'customer'` rows count, whatever their content_type (text, image, audio, video, document, location, sticker,
 * interactive taps). Bot, agent and automation rows never count; reactions are not stored as messages.
 *
 * Time: inbound rows carry Meta's whole-second timestamp, so "newer than the reference" would miss a reply sent inside the same
 * second as our message. The check is therefore `created_at >= window_start` (the reference second rounded down) excluding the
 * `pre_ids` that were already stored when the reference was recorded (e.g. the message that started the flow).
 */
async function customerRepliedAfterReference(db: AdminClient, run: FlowRunRow, ref: SendReference): Promise<boolean> {
  if (!isCustomerReplyConditionEnabledForAccount(run.account_id) || !isDurableWaitExecutionEnabledForAccount(run.account_id)) {
    throw new Error("customer_reply_capability_disabled");
  }
  const conversationIds = await contactConversationIds(db, run);
  if (!conversationIds.includes(ref.conversation_id)) throw new Error("customer_reply_reference_not_in_contact");

  // The persisted outbound row is the source of truth for the timestamp; the copy in vars is only a pointer.
  const { data: referenceRow, error: referenceError } = await db
    .from("messages").select("id, created_at, sender_type").eq("id", ref.message_id).eq("conversation_id", ref.conversation_id).maybeSingle();
  if (referenceError) throw new Error("customer_reply_reference_lookup_failed");
  const row = referenceRow as { id: string; created_at: string | null; sender_type: string } | null;
  if (!row || row.sender_type === "customer" || !row.created_at || Number.isNaN(Date.parse(row.created_at))
      || new Date(row.created_at).getTime() !== new Date(ref.sent_at).getTime()) {
    throw new Error("customer_reply_reference_invalid");
  }

  const lanes = await followUpConfig(db, run.account_id);
  let query = db.from("messages").select(lanes ? "id, message_id" : "id").in("conversation_id", conversationIds).eq("sender_type", "customer").gte("created_at", ref.window_start);
  if (ref.pre_ids.length) query = query.not("id", "in", `(${ref.pre_ids.join(",")})`);
  const { data: replies, error: repliesError } = await query.limit(lanes ? 100 : 1);
  if (repliesError) throw new Error("customer_reply_query_failed");
  if (!lanes) return (replies ?? []).length > 0;
  return (await repliesAboutTheProduct(db, run.account_id, (replies ?? []) as unknown as Array<{ id: string; message_id?: string | null }>, laneOf(run) === "reminder")).length > 0;
}

/** Resolve the reference a condition names: a send node of the CURRENT flow, or the one handed down by the calling flow. */
function resolveConditionReference(run: FlowRunRow, subjectKey: string): SendReference {
  const key = subjectKey === INHERITED_REFERENCE_KEY ? INHERITED_REFERENCE_KEY : referenceKey(currentFlowIdOf(run), subjectKey);
  const ref = typeof subjectKey === "string" && subjectKey ? parseSendReference(run.vars, key) : null;
  if (!ref) throw new Error("customer_reply_reference_missing");
  return ref;
}

/**
 * Remember the FIRST successful send of a node that a customer-activity condition (or a calling flow) points at. Never throws:
 * the message is already out, so a failure here only means the condition will fail closed later (no follow-up).
 */
async function recordSendReference(db: AdminClient, run: FlowRunRow, nodeKey: string, whatsappMessageId: string): Promise<void> {
  try {
    const key = referenceKey(currentFlowIdOf(run), nodeKey);
    if (parseSendReference(run.vars, key) || !run.conversation_id) return;
    const { data, error } = await db
      .from("messages").select("id, created_at").eq("conversation_id", run.conversation_id).eq("message_id", whatsappMessageId).maybeSingle();
    const row = data as { id: string; created_at: string | null } | null;
    if (error || !row?.created_at) throw new Error(error?.message ?? "reference_row_not_found");
    // customer messages ALREADY stored whose stamp lies inside the reference second up to our own timestamp: they predate our message and
    // must never count as a reply. A stamp AFTER our timestamp can only be an answer, so it is never excluded.
    const windowStart = floorToSecondIso(row.created_at);
    const conversationIds = await contactConversationIds(db, run);
    const { data: existing, error: existingError } = await db
      .from("messages").select("id").in("conversation_id", conversationIds).eq("sender_type", "customer").gte("created_at", windowStart).lte("created_at", row.created_at).limit(MAX_PRE_EXISTING_IDS + 1);
    if (existingError) throw new Error("pre_existing_lookup_failed");
    const preIds = ((existing ?? []) as Array<{ id: string }>).map((m) => m.id);
    if (preIds.length > MAX_PRE_EXISTING_IDS) throw new Error("too_many_messages_in_reference_second");   // cannot be told apart reliably: no reference, fail closed
    const vars = withSendReference(run.vars, key, { message_id: row.id, conversation_id: run.conversation_id, sent_at: row.created_at, window_start: windowStart, pre_ids: preIds });
    const { error: updateError } = await db.from("flow_runs").update({ vars }).eq("id", run.id).eq("account_id", run.account_id);
    if (updateError) throw new Error(updateError.message);
    run.vars = vars;
    await logEvent(db, run.id, "node_entered", nodeKey, { reason: "reply_reference_recorded", reference_message_id: row.id, pre_existing: preIds.length });
  } catch (err) {
    await logEvent(db, run.id, "error", nodeKey, { reason: "reply_reference_not_recorded", detail: err instanceof Error ? err.message : String(err) });
  }
}

/** Persist (or clear) the "do not send if the customer wrote meanwhile" guard. It stores the RESOLVED reference, so it survives returns. */
async function setReplyGuard(db: AdminClient, run: FlowRunRow, reference: SendReference | null): Promise<void> {
  const vars: Record<string, unknown> = { ...run.vars };
  if (reference) vars[REPLY_GUARD_VARS_KEY] = { reference };
  else delete vars[REPLY_GUARD_VARS_KEY];
  const { error } = await db.from("flow_runs").update({ vars }).eq("id", run.id).eq("account_id", run.account_id);
  if (error) throw new Error("customer_reply_guard_not_saved");
  run.vars = vars;
}

/** The frame of the subflow the run is inside (null for a flat run). */
async function topSubflowFrame(db: AdminClient, run: FlowRunRow): Promise<{ on_customer_reply: OnCustomerReply; called_at: string; return_node_key: string; caller_flow_id: string; callee_flow_id: string } | null> {
  if (!run.current_flow_id) return null;
  const { data, error } = await db
    .from("flow_run_subflow_frames").select("on_customer_reply, called_at, return_node_key, caller_flow_id, callee_flow_id")
    .eq("flow_run_id", run.id).eq("account_id", run.account_id).order("depth", { ascending: false }).limit(1).maybeSingle();
  if (error) throw new Error("subflow_frame_lookup_failed");
  return (data as never) ?? null;
}

/**
 * A SPONTANEOUS reply is a customer message that reached the run while it sat parked on a wait (recorded as reply_received
 * with during_wait). Answers to a button, a list or a collect_input are consumed by that node and never recorded this way, so
 * they do not count. Evidence comes from the append-only event log, written strictly when the reply arrives.
 */
async function spontaneousReplySince(db: AdminClient, run: FlowRunRow, sinceIso: string): Promise<boolean> {
  const { data, error } = await db
    .from("flow_run_events").select("id").eq("flow_run_id", run.id).eq("event_type", "reply_received").eq("payload->>during_wait", "true").gt("created_at", sinceIso).limit(1);
  if (error) throw new Error("spontaneous_reply_lookup_failed");
  return (data ?? []).length > 0;
}

/**
 * Right before any send, look again at everything that says "do not send this follow-up":
 *   1. the P7 guard armed by a condition that answered "did not reply" (a customer message newer than the reference), and
 *   2. inside a subflow called with on_customer_reply = stop, a spontaneous reply that arrived while the run was parked.
 * Closes the long part of the race (everything between the decision and the send); the few milliseconds of the Meta call itself
 * cannot be closed and are documented. If the answer cannot be determined the run ends WITHOUT sending.
 * Returns true when the send must NOT happen (the run has been ended here).
 */
async function sendSuppressedByReplyGuard(db: AdminClient, run: FlowRunRow, nodeKey: string): Promise<boolean> {
  const guard = run.vars[REPLY_GUARD_VARS_KEY] as { reference?: unknown } | undefined;
  if (!guard && !run.current_flow_id) return false;
  try {
    if (guard) {
      const reference = parseReferenceObject(guard.reference);
      if (!reference) throw new Error("reply_guard_reference_invalid");
      if (await customerRepliedAfterReference(db, run, reference)) {
        await logEvent(db, run.id, "node_entered", nodeKey, { reason: "send_suppressed_customer_replied" });
        await endRun(db, run.id, "completed", "customer_replied_before_send");
        return true;
      }
    }
    const frame = await topSubflowFrame(db, run);
    if (frame?.on_customer_reply === "stop" && (await spontaneousReplySince(db, run, frame.called_at))) {
      await logEvent(db, run.id, "node_entered", nodeKey, { reason: "send_suppressed_spontaneous_reply" });
      await endRun(db, run.id, "completed", "customer_replied_in_subflow");
      return true;
    }
    return false;
  } catch (err) {
    await logEvent(db, run.id, "error", nodeKey, { reason: "reply_guard_failed", code: err instanceof Error ? err.message : "unknown" });
    await endRun(db, run.id, "failed", "reply_guard_failed");
    return true;
  }
}

/**
 * Write the intent to send BEFORE calling Meta, for EVERY send the Flows engine makes (plain flows included: the protection is not
 * limited to flows that use durable waits or subflows). If the process dies afterwards, the run shows an intent without a matching
 * message_sent: the outcome is UNKNOWN and recovery must not resend it. If the intent cannot be written, nothing is sent: the run
 * ends as failed (send_intent_not_recorded) and no retry is attempted.
 */
async function recordSendIntent(db: AdminClient, run: FlowRunRow, nodeKey: string, nodeType: string, extra: Record<string, unknown> = {}): Promise<boolean> {
  const ok = await logEventStrict(db, run.id, "node_entered", nodeKey, { reason: "send_intent", node_type: nodeType, flow_id: currentFlowIdOf(run), attempt: randomUUID(), ...extra });
  if (!ok) {
    await logEvent(db, run.id, "error", nodeKey, { reason: "send_intent_not_recorded" });
    await endRun(db, run.id, "failed", "send_intent_not_recorded");
  }
  return ok;
}

/**
 * Resolve a condition node's subject value from DB / run state, then
 * call the pure `evaluateConditionPredicate`. Splits out so the
 * predicate itself stays unit-testable without a Supabase mock.
 *
 * Subject sources:
 *   - `var` → `flow_runs.vars[subject_key]` (captured by collect_input
 *     or http_fetch in v2).
 *   - `tag` → present iff `contact_tags(contact_id, tag_id)` exists.
 *     `subject_key` IS the tag UUID; the SELECT returns 1 row or 0.
 *   - `contact_field` → one of name/email/phone/company on `contacts`.
 */
async function evaluateConditionRule(
  db: AdminClient,
  run: FlowRunRow,
  cfg: ConditionRule,
): Promise<boolean> {
  if (cfg.subject === CUSTOMER_ACTIVITY_SUBJECT) {
    if (cfg.operator !== REPLIED_AFTER_REFERENCE_OPERATOR) throw new Error("customer_reply_operator_invalid");
    return customerRepliedAfterReference(db, run, resolveConditionReference(run, cfg.subject_key));
  }
  if (!run.contact_id && cfg.subject !== "var") {
    throw new Error("condition_contact_missing");
  }
  let subjectValue: string | undefined;
  if (cfg.subject === "var") {
    const v = run.vars[cfg.subject_key];
    subjectValue = typeof v === "string" ? v : v === undefined ? undefined : String(v);
  } else if (cfg.subject === "tag") {
    // The service client bypasses RLS: establish both ownership links before
    // looking at the join row, rather than trusting an id from JSONB.
    const [{ data: contact, error: contactError }, { data: tag, error: tagError }] = await Promise.all([
      db.from("contacts").select("id").eq("id", run.contact_id!).eq("account_id", run.account_id).maybeSingle(),
      db.from("tags").select("id").eq("id", cfg.subject_key).eq("account_id", run.account_id).maybeSingle(),
    ]);
    if (contactError || tagError) throw new Error("condition_reference_lookup_failed");
    if (!contact) throw new Error("condition_contact_not_in_account");
    if (!tag) throw new Error("condition_tag_not_in_account");
    const { count, error } = await db
      .from("contact_tags")
      .select("contact_id", { count: "exact", head: true })
      .eq("contact_id", run.contact_id!)
      .eq("tag_id", cfg.subject_key);
    if (error) throw new Error("condition_tag_lookup_failed");
    // For tags, "present" really is the only meaningful test — the
    // `present`/`absent` operators are the natural fit. equals/contains
    // against a tag UUID would still work mechanically (compare its
    // existence to the value).
    subjectValue = (count ?? 0) > 0 ? cfg.subject_key : undefined;
  } else {
    const { data: contact, error: contactError } = await db
      .from("contacts")
      .select("id, name, email, phone, company")
      .eq("id", run.contact_id!)
      .eq("account_id", run.account_id)
      .maybeSingle();
    if (contactError) throw new Error("condition_contact_lookup_failed");
    if (!contact) throw new Error("condition_contact_not_in_account");
    if (cfg.subject_key.startsWith("custom:")) {
      if (!isCustomConditionEnabledForAccount(run.account_id)) {
        throw new Error("custom_condition_capability_disabled");
      }
      const customFieldId = cfg.subject_key.slice("custom:".length);
      if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(customFieldId)) {
        throw new Error("custom_condition_reference_invalid");
      }
      const { data: field, error: fieldError } = await db
        .from("custom_fields").select("id")
        .eq("id", customFieldId).eq("account_id", run.account_id).maybeSingle();
      if (fieldError) throw new Error("custom_condition_field_lookup_failed");
      if (!field) throw new Error("custom_condition_field_not_in_account");
      const { data: value, error: valueError } = await db
        .from("contact_custom_values").select("value")
        .eq("contact_id", run.contact_id!).eq("custom_field_id", customFieldId).maybeSingle();
      if (valueError) throw new Error("custom_condition_value_lookup_failed");
      const raw = (value as { value?: unknown } | null)?.value;
      subjectValue = typeof raw === "string" && raw.length > 0 ? raw : undefined;
    } else {
      if (!(NATIVE_CONTACT_CONDITION_FIELDS as readonly string[]).includes(cfg.subject_key)) {
        throw new Error("condition_native_field_invalid");
      }
      const raw = (contact as Record<string, unknown>)[cfg.subject_key];
      subjectValue = typeof raw === "string" && raw.length > 0 ? raw : undefined;
    }
  }
  return evaluateConditionPredicate({
    operator: cfg.operator,
    subjectValue,
    configValue: cfg.value,
    caseSensitive: cfg.case_sensitive === false ? false : true,
  });
}

/**
 * Evaluate a `condition` node, legacy (one rule on the node) or compound (several rules, `all` / `any`).
 *
 * Rules run in order and stop as soon as the answer is decided (`all` at the first false, `any` at the first true).
 * A rule that cannot be evaluated THROWS (database error, foreign reference, disabled capability): it is never turned
 * into "false", because the run would then silently take the false branch. The caller ends the run as failed.
 */
export async function evaluateConditionNode(
  db: AdminClient,
  run: FlowRunRow,
  cfg: ConditionNodeConfig | CompoundConditionNodeConfig,
): Promise<boolean> {
  const read = readConditionConfig(cfg);
  if (read.kind === "invalid") throw new Error(`condition_config_${read.error}`);
  if (read.kind === "legacy") return evaluateConditionRule(db, run, read.rule);
  if (!isCompoundConditionEnabledForAccount(run.account_id)) throw new Error("compound_condition_capability_disabled");
  for (const rule of read.rules) {
    const result = await evaluateConditionRule(db, run, rule);
    if (read.mode === "any" && result) return true;
    if (read.mode === "all" && !result) return false;
  }
  return read.mode === "all";
}

/**
 * Renders a flow text through the unified variable contract (`src/lib/variables`): `{{vars.key}}` (compatible), the contact's standard fields
 * (`{{first_name}}`...) and any custom field of the account. Resolved at SEND time from the run's account and contact, so a field changed by an
 * earlier node, or while the run was waiting, is what the customer sees. A token that names nothing renders empty (no raw braces reach the customer), except a legacy import
 * reference (`cuf_<digits>`), which stays as written until an owner maps it with `field_options.aliases`; a known variable with no value renders
 * empty or as its `{{x | fallback}}`, closing the gap it leaves.
 */
async function renderFlowText(db: AdminClient, run: FlowRunRow, template: string): Promise<string> {
  const { text } = await renderTemplate(
    db,
    template,
    { accountId: run.account_id, contactId: run.contact_id, vars: run.vars },
    { unknown: "empty", keepUnknown: LEGACY_IMPORT_TOKEN },
  );
  return text;
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/**
 * Re-check a run's status directly from the DB — never trust an
 * in-memory `run` object read before an `await` boundary (a delay node
 * sleeps for real seconds; the row can change underneath it). Used
 * exclusively by the `delay` node to detect an agent take-over that
 * happened while it was sleeping.
 */
async function isRunActive(db: AdminClient, runId: string): Promise<boolean> {
  const { data, error } = await db
    .from("flow_runs")
    .select("status")
    .eq("id", runId)
    .maybeSingle();
  if (error || !data) return false;
  return (data as { status: string }).status === "active";
}

/**
 * Write one custom field on the run's contact, then let the caller
 * advance. Mirrors `update_contact_field` in
 * src/lib/automations/engine.ts (same `custom:<id>` encoding, same
 * defense-in-depth account checks) — narrower on purpose: only
 * `custom:<id>` is accepted here, not the built-in name/email/company
 * columns, since every ManyChat "Set Custom User Field" action this
 * node replicates targets a custom field.
 *
 * Throws on any tenancy failure or DB error; the caller (the advance
 * loop) treats that as non-fatal — logged, then advances anyway — so a
 * bad field reference can't strand the customer mid-flow (same
 * tolerance `set_tag` already has for a bad tag write).
 */
async function executeSetContactField(
  db: AdminClient,
  run: FlowRunRow,
  cfg: SetContactFieldNodeConfig,
): Promise<void> {
  if (!cfg.field.startsWith("custom:")) {
    throw new Error(
      `unsupported field "${cfg.field}" — only custom:<custom_field_id> is writable from a Flow`,
    );
  }
  const customFieldId = cfg.field.slice("custom:".length);
  if (!customFieldId) {
    throw new Error(`field "${cfg.field}" is missing a custom_field_id`);
  }
  if (!run.contact_id) {
    throw new Error("set_contact_field needs a contact on the run");
  }

  // Defense in depth: the service-role client bypasses RLS. Confirm
  // BOTH sides of the write belong to this run's account — the field
  // definition AND the contact — before writing anything.
  const { data: field } = await db
    .from("custom_fields")
    .select("id")
    .eq("id", customFieldId)
    .eq("account_id", run.account_id)
    .maybeSingle();
  if (!field) {
    throw new Error(`custom field ${customFieldId} not found for this account`);
  }

  const { data: contact } = await db
    .from("contacts")
    .select("id")
    .eq("id", run.contact_id)
    .eq("account_id", run.account_id)
    .maybeSingle();
  if (!contact) {
    throw new Error(`contact ${run.contact_id} not found for this account`);
  }

  const value = await renderFlowText(db, run, cfg.value);

  // Upsert on the table's UNIQUE(contact_id, custom_field_id) so
  // repeated visits to this node overwrite rather than duplicate.
  const { error } = await db.from("contact_custom_values").upsert(
    { contact_id: run.contact_id, custom_field_id: customFieldId, value },
    { onConflict: "contact_id,custom_field_id" },
  );
  if (error) throw error;
}

async function endRun(
  db: AdminClient,
  runId: string,
  status: "completed" | "handed_off" | "timed_out" | "failed" | "paused_by_agent",
  reason: string,
): Promise<void> {
  const ended = { status, ended_at: new Date().toISOString(), end_reason: reason };
  // A lost write leaves the run `active`, which blocks every new flow for the contact.
  const { result } = await retryOn503("flows.end_run", () => db.from("flow_runs").update(ended).eq("id", runId));
  if (result?.error) console.error("[flows] endRun failed:", result.error.message);
}

/**
 * A blocked-contact race (agent blocks the contact while a send node
 * was already in flight) must end the run with the SAME status +
 * end_reason the block route itself sets — never let the generic
 * send-failure catch a caller might otherwise fall into relabel this
 * as a plain send failure. That would both misreport why the run
 * stopped AND, since the block route's own pause-active-runs UPDATE is
 * scoped `WHERE status='active'`, could race past this run entirely if
 * this write landed first with some other status.
 */
async function endRunForContactBlocked(
  db: AdminClient,
  runId: string,
  nodeKey: string | null,
  /** "order_confirmed" when the shared send guard refused the send because "Confirmar pedido" stopped this run (AutomatedSendStoppedError). */
  reason: "contact_blocked" | "order_confirmed" = "contact_blocked",
): Promise<void> {
  await logEvent(db, runId, "error", nodeKey, { reason });
  await endRun(db, runId, "paused_by_agent", reason);
}

/** Why the shared send guard refused: a blocked contact, or an order confirmed after this run started. */
function sendGuardReason(err: unknown): "contact_blocked" | "order_confirmed" {
  return err instanceof AutomatedSendStoppedError ? "order_confirmed" : "contact_blocked";
}

/** Re-read what the push / pop RPCs changed on the run, so the in-memory copy never disagrees with the database. */
async function refreshRunAfterStackChange(db: AdminClient, run: FlowRunRow): Promise<boolean> {
  const { data, error } = await db.from("flow_runs").select("vars, current_flow_id, current_node_key, status").eq("id", run.id).eq("account_id", run.account_id).maybeSingle();
  const row = data as { vars: Record<string, unknown>; current_flow_id: string | null; current_node_key: string | null; status: string } | null;
  if (error || !row || row.status !== "active") return false;
  run.vars = row.vars ?? {}; run.current_flow_id = row.current_flow_id; run.current_node_key = row.current_node_key;
  return true;
}

/** Read-only (STABLE) check whose failure ends the customer's run, so a gateway 503 is retried first. */
async function verifyRunStack(db: AdminClient, run: FlowRunRow) {
  const { result } = await retryOn503("verify_flow_run_stack", () =>
    db.rpc("verify_flow_run_stack", { p_account_id: run.account_id, p_run_id: run.id }));
  return result;
}

/** The graph of the flow the run is now inside, checked against the pins the frames hold. A mismatch ends the run. */
async function loadStackGraph(db: AdminClient, run: FlowRunRow, nodeKey: string): Promise<Map<string, FlowNodeRow> | null> {
  const graph = await loadAllNodes(db, currentFlowIdOf(run));
  const { data, error } = await verifyRunStack(db, run);
  const verdict = data as { ok?: boolean; reason?: string } | null;
  if (error || !verdict?.ok || !graph.has(nodeKey)) {
    await logEvent(db, run.id, "error", nodeKey, { reason: "subflow_stack_invalid", code: error ? "rpc_failed" : (verdict?.reason ?? (graph.has(nodeKey) ? "unknown" : "node_missing")) });
    await endRun(db, run.id, "failed", "subflow_stack_invalid");
    return null;
  }
  return graph;
}

/**
 * execute_flow: call another flow of the same account and come back. The database is the authority (migration 070 re-checks the
 * account, the call node, depth, cycles, enablement and pins both graphs); this function only prepares the call and moves on.
 */
async function enterSubflow(
  db: AdminClient,
  run: FlowRunRow,
  node: FlowNodeRow,
): Promise<{ kind: "ended" } | { kind: "entered"; nodes: Map<string, FlowNodeRow>; entryNodeKey: string }> {
  const fail = async (reason: string, detail?: string): Promise<{ kind: "ended" }> => {
    await logEvent(db, run.id, "error", node.node_key, { reason, ...(detail ? { detail } : {}) });
    await endRun(db, run.id, "failed", reason);
    return { kind: "ended" };
  };
  if (!isSubflowExecutionEnabledForAccount(run.account_id)) return fail("subflow_execution_not_enabled");
  const cfg = node.config as unknown as ExecuteFlowNodeConfig;
  if (typeof cfg.target_flow_id !== "string" || typeof cfg.next_node_key !== "string" || !cfg.next_node_key) return fail("invalid_execute_flow_config");
  const policy: OnCustomerReply = cfg.on_customer_reply === "continue" ? "continue" : "stop";
  // The caller's chosen reference (a send node of THIS flow) travels with the call. Missing => the callee fails closed if it needs it.
  const reference = cfg.reference_node_key ? parseSendReference(run.vars, referenceKey(currentFlowIdOf(run), cfg.reference_node_key)) : null;
  if (cfg.reference_node_key && !reference) return fail("subflow_reference_missing");
  const { data, error } = await db.rpc("push_flow_subflow", {
    p_account_id: run.account_id, p_run_id: run.id, p_call_node_key: node.node_key, p_callee_flow_id: cfg.target_flow_id,
    p_return_node_key: cfg.next_node_key, p_reference: reference, p_on_customer_reply: policy,
  });
  const result = data as { ok?: boolean; reason?: string; entry_node_key?: string; depth?: number } | null;
  if (error || !result?.ok || !result.entry_node_key) return fail(`subflow_call_refused:${error ? "rpc_failed" : (result?.reason ?? "unknown")}`);
  if (!(await refreshRunAfterStackChange(db, run))) return { kind: "ended" };
  await logEvent(db, run.id, "node_entered", node.node_key, { reason: "subflow_called", callee_flow_id: cfg.target_flow_id, depth: result.depth, return_node_key: cfg.next_node_key, on_customer_reply: policy });
  const graph = await loadStackGraph(db, run, result.entry_node_key);
  return graph ? { kind: "entered", nodes: graph, entryNodeKey: result.entry_node_key } : { kind: "ended" };
}

/**
 * "End this subflow and return" reached inside a called flow. The caller continues ONLY if: the stack is intact, and (policy stop)
 * the customer did not write spontaneously while the callee was parked. Otherwise the run ends here and the caller never resumes.
 */
async function leaveSubflow(
  db: AdminClient,
  run: FlowRunRow,
  node: FlowNodeRow,
): Promise<{ kind: "ended" } | { kind: "returned"; nodes: Map<string, FlowNodeRow>; returnNodeKey: string }> {
  const fail = async (reason: string, detail?: string): Promise<{ kind: "ended" }> => {
    await logEvent(db, run.id, "error", node.node_key, { reason, ...(detail ? { detail } : {}) });
    await endRun(db, run.id, "failed", reason);
    return { kind: "ended" };
  };
  const calleeFlowId = currentFlowIdOf(run);
  let frame: Awaited<ReturnType<typeof topSubflowFrame>>;
  try {
    frame = await topSubflowFrame(db, run);
    if (frame?.on_customer_reply === "stop" && (await spontaneousReplySince(db, run, frame.called_at))) {
      await logEvent(db, run.id, "node_entered", node.node_key, { reason: "return_cancelled_spontaneous_reply", callee_flow_id: calleeFlowId });
      await endRun(db, run.id, "completed", "customer_replied_in_subflow");
      return { kind: "ended" };
    }
  } catch (err) {
    return fail("subflow_return_check_failed", err instanceof Error ? err.message : undefined);
  }
  if (!frame) return fail("subflow_frame_missing");
  const { data, error } = await db.rpc("pop_flow_subflow", { p_account_id: run.account_id, p_run_id: run.id, p_expected_callee_flow_id: calleeFlowId });
  const result = data as { ok?: boolean; reason?: string; return_node_key?: string } | null;
  if (error || !result?.ok || !result.return_node_key) return fail(`subflow_return_refused:${error ? "rpc_failed" : (result?.reason ?? "unknown")}`);
  if (!(await refreshRunAfterStackChange(db, run))) return { kind: "ended" };
  await logEvent(db, run.id, "node_entered", node.node_key, { reason: "subflow_returned", callee_flow_id: calleeFlowId, return_node_key: result.return_node_key });
  const graph = await loadStackGraph(db, run, result.return_node_key);
  return graph ? { kind: "returned", nodes: graph, returnNodeKey: result.return_node_key } : { kind: "ended" };
}

// ============================================================
// The synchronous advance loop. Walks through auto-advance nodes
// until it hits one that suspends (send_buttons/send_list) or
// terminates (handoff/end). Each suspending node persists the
// new current_node_key before returning.
// ============================================================

/** Node types whose execution puts something in front of the customer (or hands them over). */
const SENDING_NODES = new Set<string>(["send_message", "send_media", "send_product_audios", "collect_input", "send_buttons", "send_list", "handoff"]);

/** Every pass, whoever starts it (webhook, scheduler, manual start, recovery), marks its contact busy while it runs. */
async function advanceFromNodeKey(
  db: AdminClient,
  run: FlowRunRow,
  startNodeKey: string,
  initialNodes: Map<string, FlowNodeRow>,
): Promise<{ outcome: "advanced" | "completed" | "handed_off" }> {
  const release = claimContact(run.account_id, run.contact_id!);
  const turn = await takeContactTurn(db, run.account_id, run.contact_id!, false);
  try {
    return await advancePass(db, run, startNodeKey, initialNodes, turn);
  } finally {
    if (laneOf(run) === "follow_up_pending") await promoteIfSent(db, run);
    release();
    await turn.release();
  }
}

async function advancePass(
  db: AdminClient,
  run: FlowRunRow,
  startNodeKey: string,
  initialNodes: Map<string, FlowNodeRow>,
  turn: ContactTurn,
): Promise<{ outcome: "advanced" | "completed" | "handed_off" }> {
  let currentKey: string | null = startNodeKey;
  // The graph the run is walking. It changes when the run enters a subflow or returns from one (execute_flow / end).
  let nodes = initialNodes;
  let referenceKeys = referencedSendKeys(nodes.values());
  // Loop protection (the validator does not reject cycles): see pass-guard.ts.
  const guard = createPassGuard();
  let stoppedBy: Exclude<PassVerdict, "ok"> = "step_limit";
  for (;;) {
    if (!currentKey) {
      await logEvent(db, run.id, "error", null, {
        reason: "next_node_key was null mid-advance",
      });
      await endRun(db, run.id, "failed", "missing_next_node");
      return { outcome: "completed" };
    }
    const node: FlowNodeRow | null = nodes.get(currentKey) ?? null;
    if (!node) {
      await logEvent(db, run.id, "error", currentKey, {
        reason: "node_not_found",
      });
      await endRun(db, run.id, "failed", "node_not_found");
      return { outcome: "completed" };
    }
    const verdict = guard.visit(currentFlowIdOf(run), node.node_key, SENDING_NODES.has(node.node_type));
    if (verdict !== "ok") {
      stoppedBy = verdict;
      break;
    }
    // Fence: a pass that stalled past its lease and lost the contact to somebody else sends nothing more.
    if (SENDING_NODES.has(node.node_type) && !(await turn.stillMine())) {
      if (turn.unconfirmed) {
        // Nobody is known to have taken it and nothing was sent for this node: record it, so recovery resumes here and repeats nothing.
        await db.from("flow_runs").update({ current_node_key: node.node_key, last_advanced_at: new Date().toISOString() }).eq("id", run.id).eq("account_id", run.account_id).eq("status", "active");
      }
      await logEvent(db, run.id, "error", node.node_key, { reason: turn.unconfirmed ? "turn_unconfirmed" : "turn_lost" });
      return { outcome: "advanced" };
    }
    await logEvent(db, run.id, "node_entered", node.node_key, {
      node_type: node.node_type,
    });

    if (node.node_type === "start") {
      currentKey = (node.config as unknown as StartNodeConfig).next_node_key;
      continue;
    }
    if (
      node.node_type === "send_message" || node.node_type === "send_media" || node.node_type === "collect_input" ||
      node.node_type === "send_buttons" || node.node_type === "send_list"
    ) {
      // Re-validate everything that says "do not send this follow-up", then write the intent BEFORE the Meta call.
      if (await sendSuppressedByReplyGuard(db, run, node.node_key)) return { outcome: "completed" };
      if (!(await recordSendIntent(db, run, node.node_key, node.node_type))) return { outcome: "completed" };
    }
    if (node.node_type === "send_message") {
      const cfg = node.config as unknown as SendMessageNodeConfig;
      const sendStartedAt = Date.now();
      try {
        const { whatsapp_message_id, recipient_kind } = await engineSendText({
          accountId: run.account_id,
    userId: run.user_id,
          conversationId: run.conversation_id!,
          contactId: run.contact_id!,
          flowRunId: run.id,
          text: await renderFlowText(db, run, cfg.text),
        });
        await logEvent(db, run.id, "message_sent", node.node_key, {
          node_type: "send_message",
          whatsapp_message_id,
          ...(recipient_kind ? { recipient_kind } : {}),
        });
        if (referenceKeys.has(node.node_key)) await recordSendReference(db, run, node.node_key, whatsapp_message_id);
        if (cfg.mark_payment_pending_24h === true) {
          // A failed badge write cannot turn a successful WhatsApp send into a retry.
          const sentAt = new Date();
          try {
            const { error: badgeError } = await db.from("commercial_payment_pending").upsert({
              account_id: run.account_id,
              conversation_id: run.conversation_id!,
              sent_at: sentAt.toISOString(),
              expires_at: paymentPendingExpiry(sentAt).toISOString(),
            }, { onConflict: "account_id,conversation_id" });
            if (badgeError) console.error("[flows] commercial payment badge write failed:", badgeError.message);
          } catch (badgeError) {
            console.error("[flows] commercial payment badge write failed:", badgeError);
          }
        }
      } catch (err) {
        if (err instanceof ContactBlockedError) {
          await endRunForContactBlocked(db, run.id, node.node_key, sendGuardReason(err));
          return { outcome: "completed" };
        }
        await logEvent(db, run.id, "error", node.node_key, {
          reason: "send_text_failed",
          detail: err instanceof Error ? err.message : String(err),
          diag: describeSendError(err, sendStartedAt),
        });
        await endRun(db, run.id, "failed", "send_text_failed");
        return { outcome: "completed" };
      }
      currentKey = cfg.next_node_key;
      continue;
    }
    if (node.node_type === "send_media") {
      const cfg = node.config as unknown as SendMediaNodeConfig;
      const sendStartedAt = Date.now();
      try {
        const { whatsapp_message_id, recipient_kind } = await engineSendMedia({
          accountId: run.account_id,
    userId: run.user_id,
          conversationId: run.conversation_id!,
          contactId: run.contact_id!,
          flowRunId: run.id,
          kind: cfg.media_type,
          link: cfg.media_url,
          caption: cfg.caption
            ? await renderFlowText(db, run, cfg.caption)
            : undefined,
          filename: cfg.filename,
          // An audio node is always a native voice note; engineSendMedia
          // refuses anything else for audio and drops caption/filename.
          voice: cfg.media_type === "audio" ? true : undefined,
          // TEMPORARY ManyChat coexistence bridge (PENDIENTE 02.1B) —
          // ignored by meta-send.ts under Meta transport. No ManyChat
          // dependency here: engine.ts only ever hands the config
          // value through.
          manychatBridgeFlowNs: cfg.manychat_bridge_flow_ns,
        });
        await logEvent(db, run.id, "message_sent", node.node_key, {
          node_type: "send_media",
          media_type: cfg.media_type,
          ...(cfg.media_type === "audio" ? { voice: true } : {}),
          whatsapp_message_id,
          ...(recipient_kind ? { recipient_kind } : {}),
        });
        if (referenceKeys.has(node.node_key)) await recordSendReference(db, run, node.node_key, whatsapp_message_id);
      } catch (err) {
        if (err instanceof ContactBlockedError) {
          await endRunForContactBlocked(db, run.id, node.node_key, sendGuardReason(err));
          return { outcome: "completed" };
        }
        await logEvent(db, run.id, "error", node.node_key, {
          reason: "send_media_failed",
          detail: err instanceof Error ? err.message : String(err),
          diag: describeSendError(err, sendStartedAt),
        });
        await endRun(db, run.id, "failed", "send_media_failed");
        return { outcome: "completed" };
      }
      currentKey = cfg.next_node_key;
      continue;
    }
    if (node.node_type === "send_product_audios") {
      // "Audios por producto": the catalog sequence is sent by src/lib/flows/product-audios.ts over audio_guide_requests/_sends. The run is
      // never marked complete while audios are missing: anything but "every audio sent" (or a deliberate route) ends it as failed.
      const result = await executeSendProductAudios({ db: db as never, run, nodeKey: node.node_key, config: node.config });
      if (result.kind === "next") {
        await logEvent(db, run.id, "message_sent", node.node_key, { node_type: "send_product_audios", ...result.detail });
        currentKey = result.nodeKey;
        continue;
      }
      if (result.kind === "blocked") {
        await endRunForContactBlocked(db, run.id, node.node_key);
        return { outcome: "completed" };
      }
      if (result.kind === "paused") {
        // "Confirmar pedido" stopped this run (its audio sequence halted): close it with the same status/end_reason the guard uses.
        if (result.reason === "order_confirmed") {
          await endRunForContactBlocked(db, run.id, node.node_key, "order_confirmed");
          return { outcome: "completed" };
        }
        // A person took over (the run is no longer active): stop quietly, exactly like a delay that wakes up to a paused run.
        await logEvent(db, run.id, "error", node.node_key, { reason: result.reason });
        return { outcome: "completed" };
      }
      await logEvent(db, run.id, "error", node.node_key, { reason: result.reason, node_type: "send_product_audios", ...(result.detail ?? {}) });
      await endRun(db, run.id, "failed", result.reason.split(":")[0]);
      return { outcome: "completed" };
    }
    if (node.node_type === "collect_input") {
      // Send the prompt and suspend. Customer's next TEXT reply will
      // wake us up via handleReplyForActiveRun's collect_input branch.
      const cfg = node.config as unknown as CollectInputNodeConfig;
      try {
        const { whatsapp_message_id, recipient_kind } = await engineSendText({
          accountId: run.account_id,
    userId: run.user_id,
          conversationId: run.conversation_id!,
          contactId: run.contact_id!,
          flowRunId: run.id,
          text: await renderFlowText(db, run, cfg.prompt_text),
        });
        await logEvent(db, run.id, "message_sent", node.node_key, {
          node_type: "collect_input",
          whatsapp_message_id,
          ...(recipient_kind ? { recipient_kind } : {}),
        });
        const { data: msg } = await db
          .from("messages")
          .select("id")
          .eq("message_id", whatsapp_message_id)
          .maybeSingle();
        await db
          .from("flow_runs")
          .update({
            last_prompt_message_id: (msg as { id: string } | null)?.id ?? null,
          })
          .eq("id", run.id);
      } catch (err) {
        if (err instanceof ContactBlockedError) {
          await endRunForContactBlocked(db, run.id, node.node_key, sendGuardReason(err));
          return { outcome: "completed" };
        }
        await logEvent(db, run.id, "error", node.node_key, {
          reason: "collect_input_prompt_failed",
          detail: err instanceof Error ? err.message : String(err),
          diag: describeSendError(err),
        });
        await endRun(db, run.id, "failed", "collect_input_prompt_failed");
        return { outcome: "completed" };
      }
      const advanced = await advanceCurrentNodeKey(
        db,
        run.id,
        run.current_node_key,
        node.node_key,
      );
      if (!advanced) {
        await logEvent(db, run.id, "error", node.node_key, {
          reason: "lost_race_during_advance",
        });
      }
      return { outcome: "advanced" };
    }
    if (node.node_type === "condition") {
      const cfg = node.config as unknown as ConditionNodeConfig & CompoundConditionNodeConfig;
      let branch: "true" | "false";
      try {
        branch = (await evaluateConditionNode(db, run, cfg))
          ? "true"
          : "false";
      } catch (err) {
        await logEvent(db, run.id, "error", node.node_key, {
          reason: "condition_evaluation_failed",
          // Do not persist database messages or resolved field values in the
          // run event; they can contain tenant or customer data.
          code: err instanceof Error ? err.message : "condition_unknown_error",
        });
        await endRun(db, run.id, "failed", "condition_evaluation_failed");
        return { outcome: "completed" };
      }
      if (cfg.subject === CUSTOMER_ACTIVITY_SUBJECT) {
        // "Did not reply" arms the guard so every later send re-checks right before going out; "replied" disarms it.
        try {
          await setReplyGuard(db, run, branch === "false" ? resolveConditionReference(run, cfg.subject_key) : null);
        } catch (err) {
          await logEvent(db, run.id, "error", node.node_key, { reason: "reply_guard_failed", code: err instanceof Error ? err.message : "unknown" });
          await endRun(db, run.id, "failed", "reply_guard_failed");
          return { outcome: "completed" };
        }
      }
      currentKey =
        branch === "true" ? cfg.true_next : cfg.false_next;
      await logEvent(db, run.id, "node_entered", node.node_key, {
        condition_result: branch,
        advancing_to: currentKey,
      });
      continue;
    }
    if (node.node_type === "set_tag") {
      const cfg = node.config as unknown as SetTagNodeConfig;
      try {
        if (cfg.mode === "add") {
          await addContactTagAndDispatch({
            db,
            accountId: run.account_id,
            contactId: run.contact_id!,
            tagId: cfg.tag_id,
            context: {
              conversation_id: run.conversation_id ?? undefined,
              vars: run.vars,
            },
          });
        } else {
          await removeContactTag(db, {
            accountId: run.account_id,
            contactId: run.contact_id!,
            tagId: cfg.tag_id,
          });
        }
      } catch (err) {
        // Non-fatal — log + advance. A tag-write failure shouldn't
        // strand the customer mid-flow.
        await logEvent(db, run.id, "error", node.node_key, {
          reason: "set_tag_failed",
          detail: err instanceof Error ? err.message : String(err),
        });
      }
      currentKey = cfg.next_node_key;
      continue;
    }
    if (node.node_type === "delay" && isDurableWaitConfig(node.config)) {
      // Durable wait (migration 069): never sleep in-process. Park the run and let the scheduler resume it.
      const cfg = node.config as unknown as DelayNodeConfig;
      if (!isDurableWaitExecutionEnabledForAccount(run.account_id)) {
        // Fail CLOSED: a build or a flag that cannot honour the wait must not run the steps after it early.
        await logEvent(db, run.id, "error", node.node_key, { reason: "durable_wait_not_enabled" });
        await endRun(db, run.id, "failed", "durable_wait_not_enabled");
        return { outcome: "completed" };
      }
      const wait = durableWaitSeconds(cfg);
      if (!wait.ok || !cfg.next_node_key || !nodes.has(cfg.next_node_key)) {
        await logEvent(db, run.id, "error", node.node_key, { reason: "invalid_durable_wait", detail: wait.ok ? "next_node_missing" : wait.reason });
        await endRun(db, run.id, "failed", "invalid_durable_wait");
        return { outcome: "completed" };
      }
      const resumeAt = computeResumeAt(wait.seconds, new Date());
      const { data: scheduled, error: scheduleError } = await db.rpc("schedule_flow_wait", {
        p_account_id: run.account_id,
        p_run_id: run.id,
        p_node_key: node.node_key,
        p_wait_until: resumeAt.toISOString(),
      });
      if (scheduleError) {
        await logEvent(db, run.id, "error", node.node_key, { reason: "wait_schedule_failed", detail: scheduleError.message });
        await endRun(db, run.id, "failed", "wait_schedule_failed");
        return { outcome: "completed" };
      }
      if (scheduled !== true) {
        // The run is no longer active (an agent took over, the contact was blocked...): do NOT touch its status.
        await logEvent(db, run.id, "node_entered", node.node_key, { reason: "wait_not_scheduled_run_no_longer_active" });
        return { outcome: "completed" };
      }
      await logEvent(db, run.id, "node_entered", node.node_key, {
        node_type: "delay",
        durable: true,
        amount: cfg.amount,
        unit: cfg.unit,
        resume_at: resumeAt.toISOString(),
      });
      return { outcome: "advanced" };
    }
    if (node.node_type === "delay") {
      const cfg = node.config as unknown as DelayNodeConfig;
      // V1 scope: bounded [1, 30]s, in-process sleep — no scheduler, no
      // persisted "waiting" checkpoint. Clamp defensively even though
      // the builder + validator already enforce the range, since this
      // value came out of the DB, not straight from the form.
      const seconds = Math.min(30, Math.max(1, Math.floor(cfg.seconds) || 1));
      await logEvent(db, run.id, "node_entered", node.node_key, {
        node_type: "delay",
        seconds,
      });
      await sleep(seconds * 1000);
      // The flow must stay the owner of this conversation for the
      // WHOLE delay: never activate AI, never let a fallback fire, and
      // — the specific case a real sleep introduces — never keep
      // sending if a human took over while we were asleep. Re-read the
      // run's status from the DB rather than trusting the in-memory
      // `run` (read before the sleep): send-message.ts's
      // pause-on-agent-send flips status away from 'active' the
      // moment an agent replies, and that write can land at any point
      // during these up-to-30 real seconds.
      if (!(await isRunActive(db, run.id))) {
        await logEvent(db, run.id, "node_entered", node.node_key, {
          reason: "delay_aborted_run_no_longer_active",
        });
        // Deliberately does NOT call endRun() — the row's status/
        // ended_at/end_reason already reflect whatever took over
        // (typically 'paused_by_agent'), and must not be overwritten.
        return { outcome: "completed" };
      }
      currentKey = cfg.next_node_key;
      continue;
    }
    if (node.node_type === "set_contact_field") {
      const cfg = node.config as unknown as SetContactFieldNodeConfig;
      try {
        await executeSetContactField(db, run, cfg);
      } catch (err) {
        // Non-fatal — mirrors set_tag: a bad/missing field reference
        // must not strand the customer mid-flow.
        await logEvent(db, run.id, "error", node.node_key, {
          reason: "set_contact_field_failed",
          detail: err instanceof Error ? err.message : String(err),
        });
      }
      currentKey = cfg.next_node_key;
      continue;
    }
    if (node.node_type === "send_buttons") {
      try {
        await sendButtonsAndSuspend(db, run, node);
      } catch (err) {
        if (!(err instanceof ContactBlockedError)) throw err;
        await endRunForContactBlocked(db, run.id, node.node_key, sendGuardReason(err));
        return { outcome: "completed" };
      }
      // Persist the new current_node_key via optimistic UPDATE.
      const advanced = await advanceCurrentNodeKey(
        db,
        run.id,
        run.current_node_key,
        node.node_key,
      );
      if (!advanced) {
        await logEvent(db, run.id, "error", node.node_key, {
          reason: "lost_race_during_advance",
        });
      }
      return { outcome: "advanced" };
    }
    if (node.node_type === "send_list") {
      try {
        await sendListAndSuspend(db, run, node);
      } catch (err) {
        if (!(err instanceof ContactBlockedError)) throw err;
        await endRunForContactBlocked(db, run.id, node.node_key, sendGuardReason(err));
        return { outcome: "completed" };
      }
      const advanced = await advanceCurrentNodeKey(
        db,
        run.id,
        run.current_node_key,
        node.node_key,
      );
      if (!advanced) {
        await logEvent(db, run.id, "error", node.node_key, {
          reason: "lost_race_during_advance",
        });
      }
      return { outcome: "advanced" };
    }
    if (node.node_type === "handoff") {
      await executeHandoff(db, run, node);
      return { outcome: "handed_off" };
    }
    if (node.node_type === "execute_flow") {
      const call = await enterSubflow(db, run, node);
      if (call.kind === "ended") return { outcome: "completed" };
      nodes = call.nodes; referenceKeys = referencedSendKeys(nodes.values()); currentKey = call.entryNodeKey;
      guard.enterSubflow(node.node_key);
      continue;
    }
    if (node.node_type === "end") {
      if ((node.config as EndNodeConfig).scope === "subflow" && run.current_flow_id) {
        // "End this subflow and return": the caller resumes at its return node, unless the stack or the customer says otherwise.
        const back = await leaveSubflow(db, run, node);
        if (back.kind === "ended") return { outcome: "completed" };
        nodes = back.nodes; referenceKeys = referencedSendKeys(nodes.values()); currentKey = back.returnNodeKey;
        guard.leaveSubflow();
        continue;
      }
      // Default (historic behaviour): the whole execution ends, wherever the run is.
      await logEvent(db, run.id, "completed", node.node_key);
      await endRun(db, run.id, "completed", "end_node");
      return { outcome: "completed" };
    }
    // Unknown node type — shouldn't happen given the CHECK constraint.
    await logEvent(db, run.id, "error", node.node_key, {
      reason: `unknown_node_type:${node.node_type}`,
    });
    await endRun(db, run.id, "failed", "unknown_node_type");
    return { outcome: "completed" };
  }
  // Safety break — log + fail.
  await logEvent(db, run.id, "error", currentKey, {
    reason: "advance_loop_safety_break",
    detail: stoppedBy,
  });
  await endRun(db, run.id, "failed", "advance_loop_overflow");
  return { outcome: "completed" };
}

/**
 * Optimistic UPDATE — only advance current_node_key when it matches
 * the value we read at the top of dispatch. If another webhook beat
 * us, the row's pointer has already moved and our UPDATE returns
 * zero rows; we treat that as a no-op and let the other run continue.
 */
async function advanceCurrentNodeKey(
  db: AdminClient,
  runId: string,
  expectedOldKey: string | null,
  newKey: string,
): Promise<boolean> {
  // PostgREST: when expectedOldKey is null we can't `.eq` (would match
  // any row); use `.is('current_node_key', null)` instead.
  let q = db
    .from("flow_runs")
    .update({
      current_node_key: newKey,
      last_advanced_at: new Date().toISOString(),
    })
    .eq("id", runId)
    .eq("status", "active");
  if (expectedOldKey === null) {
    q = q.is("current_node_key", null);
  } else {
    q = q.eq("current_node_key", expectedOldKey);
  }
  const { data, error } = await q.select("id");
  if (error) {
    console.error("[flows] advanceCurrentNodeKey error:", error.message);
    return false;
  }
  return Array.isArray(data) && data.length > 0;
}

// ============================================================
// Replacing a run that is only waiting.
//
// `idx_one_active_run_per_contact` stays the rule: one active run per contact. The only change is WHO may free the slot: a run parked on a durable
// delay (nothing is being sent, nothing is processing) can be interrupted by a NEW flow that was explicitly chosen (manual start) or clearly selected
// by a keyword. The order is always: resolve + validate the new flow, close the old run with a compare-and-set that re-checks it is still active and
// parked, create the new run, and put the old run back if the new one could not be created.
// ============================================================

export type ReplaceReason = "replaced_by_manual_flow" | "replaced_by_keyword_flow";

/**
 * True only for a run that is parked on a durable delay of its own flow: active, `wait_until` + `wait_node_key` set, parked on the node it is at, no
 * worker holding the claim (a claimed wait is being resumed right now) and not inside a called flow. Everything else keeps the one-active-run protection.
 */
export function isReplaceableWaitingRun(run: FlowRunRow): boolean {
  return (
    run.status === "active" &&
    Boolean(run.wait_until) &&
    Boolean(run.wait_node_key) &&
    run.wait_node_key === run.current_node_key &&
    !run.wait_claim_token &&
    !run.current_flow_id
  );
}

/**
 * Closes a parked run as `paused_by_agent` + `end_reason = reason` in ONE conditional UPDATE that repeats every condition of `isReplaceableWaitingRun`
 * in the WHERE clause. `claim_due_flow_waits` and `consume_flow_wait` only touch `status = 'active'` runs, so the closed run can never be resumed.
 * `wait_until` / `wait_node_key` are kept as history. False when the run is no longer in that state (a worker claimed it, it ended, another start won).
 * The WHERE also pins the exact wait that was read (`current_node_key`, `wait_node_key`, `wait_until`): a run that was resumed and parked again on a
 * later wait between the read and this UPDATE has a new `wait_until` and is NOT the run the caller decided to replace.
 */
/** Exported for the disposable-database suite (replace-waiting-run.engine.http.test.ts); not part of the engine's public surface. */
export async function interruptWaitingRun(db: AdminClient, run: FlowRunRow, reason: ReplaceReason): Promise<boolean> {
  const { data, error } = await db
    .from("flow_runs")
    .update({ status: "paused_by_agent", ended_at: new Date().toISOString(), end_reason: reason })
    .eq("id", run.id)
    .eq("account_id", run.account_id)
    .eq("status", "active")
    .eq("wait_until", run.wait_until as string)
    .eq("wait_node_key", run.wait_node_key as string)
    .eq("current_node_key", run.current_node_key as string)
    .is("wait_claim_token", null)
    .is("current_flow_id", null)
    .select("id");
  if (error) {
    console.error("[flows] interruptWaitingRun error:", error.message);
    return false;
  }
  return Array.isArray(data) && data.length === 1;
}

/**
 * Undo of `interruptWaitingRun` when the new run could not be created. Best effort, NOT a transaction: it touches only the row this swap closed
 * (`paused_by_agent` + this `end_reason`). It fails (logged, plus an `error` event on the old run) when the contact already has another active run
 * (`idx_one_active_run_per_contact`) or the UPDATE errors; the old run then stays paused for an agent to look at, never silently resumed twice.
 */
export async function restoreInterruptedRun(db: AdminClient, run: FlowRunRow, reason: ReplaceReason): Promise<void> {
  const { data, error } = await db
    .from("flow_runs")
    .update({ status: "active", ended_at: null, end_reason: null })
    .eq("id", run.id)
    .eq("account_id", run.account_id)
    .eq("status", "paused_by_agent")
    .eq("end_reason", reason)
    .select("id");
  if (error || !Array.isArray(data) || data.length !== 1) {
    console.error("[flows] restoreInterruptedRun failed:", error?.message ?? "no row restored");
    await logEvent(db, run.id, "error", run.wait_node_key ?? null, { reason: "replace_restore_failed", replace_reason: reason, detail: error?.message ?? "no_row_restored" });
  }
}

type CreateRunResult = Awaited<ReturnType<typeof createAndStartFlowRun>>;

/** The new flow must already be resolved and validated by the caller. `stale` means the old run was no longer parked: nothing was changed. */
async function replaceWaitingRunAndStart(
  db: AdminClient,
  waiting: FlowRunRow,
  reason: ReplaceReason,
  flow: FlowRow,
  contactId: string,
  conversationId: string | null,
  nodes: Map<string, FlowNodeRow>,
  startedEventPayloadExtra: Record<string, unknown>,
): Promise<CreateRunResult | { kind: "stale" }> {
  if (!(await interruptWaitingRun(db, waiting, reason))) return { kind: "stale" };
  let result: CreateRunResult;
  try {
    result = await createAndStartFlowRun(db, flow, contactId, conversationId, nodes, {
      ...startedEventPayloadExtra,
      replaced_run_id: waiting.id,
      replaced_flow_id: waiting.flow_id,
      replaced_reason: reason,
    });
  } catch (err) {
    await restoreInterruptedRun(db, waiting, reason);
    throw err;
  }
  if (result.kind !== "started") await restoreInterruptedRun(db, waiting, reason);
  return result;
}

/**
 * Per-contact "pause keyword automations" gate, shared by the two automatic keyword entries of the dispatcher (new run, replacement of a
 * waiting run). Never used by startFlowManually, replies to an active run, waits or resumes. A failed read counts as paused: no automatic start.
 */
async function keywordAutomationsPaused(db: AdminClient, input: DispatchInboundInput): Promise<boolean> {
  return keywordAutomationsPausedFailClosed(db, input.accountId, input.contactId);
}

/**
 * Keyword path: the contact's run is parked on a delay and a text message arrives. The message selects a flow with exactly the policy of a contact
 * without a run (`findEntryFlow`: keyword triggers only here, an ambiguous word match picks nothing). Returns null — meaning "behave as before, the
 * message is a reply to the parked run" — unless a DIFFERENT flow was selected, can start for this contact, and the swap went through.
 */
async function tryReplaceWaitingRunByKeyword(
  db: AdminClient,
  waiting: FlowRunRow,
  input: DispatchInboundInput,
): Promise<DispatchInboundResult | null> {
  const flow = await findEntryFlow(db, input.accountId, input.message, false, input.restrictToFlowIds);
  if (!flow || !flow.entry_node_id || flow.id === waiting.flow_id || flow.trigger_type !== "keyword") return null;
  if (await isProtectedReminder(db, waiting)) return null;

  const { data: contactData } = await db
    .from("contacts")
    .select("id, blocked, phone")
    .eq("id", input.contactId)
    .eq("account_id", input.accountId)
    .maybeSingle();
  const contact = contactData as { id: string; blocked: boolean; phone: string | null } | null;
  if (!contact || contact.blocked) return null;
  try {
    await resolveContactTarget(db, input.accountId, contact, { origin: "flow_preflight", flowId: flow.id });
  } catch {
    return null;
  }
  const nodes = await loadAllNodes(db, flow.id);
  if (!nodes.has(flow.entry_node_id)) return null;

  const result = (await goesToReminderLane(db, flow, nodes))
    ? await createAndStartFlowRun(db, flow, input.contactId, input.conversationId, nodes, { meta_message_id: input.message.meta_message_id })
    : await replaceWaitingRunAndStart(db, waiting, "replaced_by_keyword_flow", flow, input.contactId, input.conversationId, nodes, {
    meta_message_id: input.message.meta_message_id,
  });
  if (result.kind !== "started") return null;
  return {
    consumed: true,
    flow_run_id: result.run.id,
    outcome: result.advanceOutcome === "advanced" ? "started" : (result.advanceOutcome as DispatchInboundResult["outcome"]),
  };
}

// ============================================================
// ROS-09A: a destination asked for while the product flow is still sending (see deferred-destination.ts).
// ============================================================

/**
 * The contact's product flow is sending and this text selects a destination flow: keep a reference and serve it after the product
 * flow completes. The message is consumed (as today) but does NOT count as an unknown reply, so it can no longer cut the product
 * flow short. Returns null whenever the message must be treated exactly as before.
 */
async function tryDeferDestination(
  db: AdminClient,
  run: FlowRunRow,
  input: DispatchInboundInput,
  nodes: Map<string, FlowNodeRow>,
): Promise<DispatchInboundResult | null> {
  if (input.message.kind !== "text" || !input.conversationId || run.wait_until || run.current_flow_id) return null;
  try {
    const settings = await deferredDestinationSettings(db, input.accountId);
    if (!settings || !isProductFlow(nodes.values(), settings)) return null;
    if (await keywordAutomationsPaused(db, input)) return null;
    const target = await findEntryFlow(db, input.accountId, input.message, false, input.restrictToFlowIds);
    if (!target || target.trigger_type !== "keyword" || target.id === run.flow_id) return null;
    if (!isDestinationFlow((await loadAllNodes(db, target.id)).values(), settings)) return null;
    const recorded = await captureDestination(db, {
      accountId: input.accountId,
      contactId: input.contactId,
      conversationId: input.conversationId,
      sourceRunId: run.id,
      messageId: input.message.meta_message_id,
      targetFlowId: target.id,
    });
    if (!recorded) return null;
    // Same event a reply always leaves (it is also what detects a redelivery of this message).
    await logEvent(db, run.id, "reply_received", run.current_node_key, {
      meta_message_id: input.message.meta_message_id,
      reply_kind: "text",
      reply_id: null,
      text_length: input.message.text.length,
      deferred_destination: true,
    });
    // The product flow may have finished while the message was being matched.
    await serveDeferredDestination(db, input.accountId, input.contactId);
    return { consumed: true, flow_run_id: run.id, outcome: "destination_deferred" };
  } catch (err) {
    console.error("[flows] deferred destination capture threw:", err instanceof Error ? err.message : err);
    return null;
  }
}

/**
 * Start the destination flow of ONE pending request, if the database says it may start now. Every exit that cannot prove that
 * nothing was sent leaves the claim in place: the next claim reconciles it from the run row (never a blind resend).
 */
async function serveDeferredDestination(db: AdminClient, accountId: string, contactId: string): Promise<boolean> {
  try {
    const claim = await claimDestination(db, accountId, contactId);
    if (!claim) return false;
    const skip = async (reason: string) => {
      await settleDestination(db, claim.id, { status: "skipped", reason });
      return false;
    };
    const flow = await loadFlow(db, claim.target_flow_id);
    if (!flow || flow.status !== "active" || flow.account_id !== accountId || !flow.entry_node_id) return skip("target_inactive");
    const { data: contactData, error: contactError } = await db
      .from("contacts")
      .select("id, blocked, phone")
      .eq("id", contactId)
      .eq("account_id", accountId)
      .maybeSingle();
    const contact = contactData as { id: string; blocked: boolean; phone: string | null } | null;
    if (contactError || !contact) return skip("contact_unavailable");
    if (contact.blocked) return skip("contact_blocked");
    try {
      // Phone contacts pass as always; a hidden-number contact needs this flow authorized (and every send is checked again).
      await resolveContactTarget(db, accountId, contact, { origin: "flow_preflight", flowId: flow.id });
    } catch {
      return skip("recipient_not_allowed");
    }
    const nodes = await loadAllNodes(db, flow.id);
    if (!nodes.has(flow.entry_node_id)) return skip("target_invalid");
    const result = await createAndStartFlowRun(
      db, flow, contactId, claim.conversation_id, nodes,
      { trigger_source: "deferred_destination", meta_message_id: claim.source_message_id, deferred_destination_id: claim.id, source_run_id: claim.source_run_id },
      { nodeKey: flow.entry_node_id, vars: { deferred_destination_id: claim.id } },
    );
    if (result.kind !== "started") {
      // No run row was created, so nothing was sent.
      await settleDestination(db, claim.id, { status: "pending" });
      return false;
    }
    await settleDestination(db, claim.id, { status: "started", runId: result.run.id });
    return true;
  } catch (err) {
    console.error("[flows] deferred destination serve threw:", err instanceof Error ? err.message : err);
    return false;
  }
}

/** Recovery pass (scheduler): requests left pending by a restart or by a message that arrived as the product flow was ending. */
export async function serveDueDeferredDestinations(limit = 5): Promise<{ contacts: number; started: number }> {
  const db = supabaseAdmin();
  const contacts = await openDestinationContacts(db, limit);
  let started = 0;
  for (const c of contacts) if (await serveDeferredDestination(db, c.accountId, c.contactId)) started += 1;
  return { contacts: contacts.length, started };
}

/** The run whose own prompt the customer quoted (a tap carries it). */
async function runThatAsked(db: AdminClient, runs: FlowRunRow[], wamid: string | null | undefined): Promise<FlowRunRow | null> {
  const ids = runs.map((r) => (r as FlowRunRow & { last_prompt_message_id?: string | null }).last_prompt_message_id).filter((v): v is string => Boolean(v));
  if (!wamid || !ids.length) return null;
  const { data } = await db.from("messages").select("id").in("id", ids).eq("message_id", wamid).limit(1);
  const id = (data as Array<{ id: string }> | null)?.[0]?.id;
  return runs.find((r) => id && (r as FlowRunRow & { last_prompt_message_id?: string | null }).last_prompt_message_id === id) ?? null;
}

/**
 * A product follow-up and/or a payment reminder are active next to (or without) a main run. Neither is replaced by a keyword from
 * here, and each only CONSUMES a message that answers its own question: a tap on one of its options, or anything when nobody else
 * wants it. When two questions could take the same message and nothing says which, neither does. Otherwise they keep evidence
 * that the customer wrote. `during_wait` (which cancels the return of a subflow with on_customer_reply = stop) is set only when no
 * other flow took the message: asking another flow something is not a reply to them.
 */
async function dispatchBesideFollowUp(
  db: AdminClient,
  input: DispatchInboundInput & { isFirstInboundMessage: boolean },
  main: FlowRunRow | null,
  beside: FlowRunRow[],
  busy: boolean,
  opts: { queued?: boolean; rethrow?: boolean } = {},
): Promise<DispatchInboundResult> {
  const mainLane = () => dispatchInboundToFlows(input, { ...opts, mainLaneOnly: true, busy });
  const runs = input.restrictToFlowIds ? beside.filter((r) => input.restrictToFlowIds!.includes(r.flow_id)) : beside;
  if (!runs.length) return mainLane();
  const wamid = input.message.meta_message_id;
  if (await isDuplicateInbound(db, input.accountId, input.contactId, wamid)) {
    return { consumed: true, flow_run_id: (main ?? runs[0]).id, outcome: "duplicate_inbound_ignored" };
  }
  const views = await Promise.all(runs.map(async (run) => {
    const nodes = await loadAllNodes(db, currentFlowIdOf(run));
    const cursor = nodes.get(run.current_node_key ?? "");
    return { run, nodes, cursor, asking: !run.wait_until && ["send_buttons", "send_list", "collect_input"].includes(cursor?.node_type ?? "") };
  }));
  const note = async (except?: FlowRunRow, spontaneous = false) => {
    for (const run of runs) if (run !== except) await recordFollowUpEvidence(db, run, input.message, spontaneous && Boolean(run.wait_until));
  };
  /** Somebody else took the message: the reminder does not count it as a reply. */
  const notForTheReminder = async (takenBy?: FlowRunRow) => {
    const reminder = runs.find((r) => laneOf(r) === "reminder" && r !== takenBy);
    if (reminder) await recordDestinationUse(db, { accountId: input.accountId, contactId: input.contactId, wamid, runId: reminder.id, use: "other_flow" });
  };
  const answer = async (view: (typeof views)[number]) => {
    await note(view.run);
    const result = await answerFollowUp(db, view.run, input, view.nodes);
    if (result.consumed) await notForTheReminder(view.run);
    return result;
  };
  const ambiguous = async (): Promise<DispatchInboundResult> => {
    await note();
    for (const run of runs) await logEvent(db, run.id, "error", run.current_node_key, { reason: "ambiguous_reply", meta_message_id: wamid });
    return { consumed: false, outcome: "no_match" };
  };

  if (busy && views.some((v) => v.asking)) {
    // Its cursor is still the question while the branch is going out: record, never start the branch again.
    await note();
    return mainLane();
  }
  if (input.message.kind === "interactive_reply") {
    const reply = input.message.reply_id;
    const matches = views.filter((v) => v.asking && v.cursor && matchReplyId(v.cursor, reply));
    if (matches.length) {
      const quoted = await runThatAsked(db, main ? [main, ...runs] : runs, input.message.context_message_id);
      const chosen = matches.find((v) => v.run === quoted) ?? (quoted !== main || !main ? (matches.length === 1 ? matches[0] : null) : undefined);
      if (chosen) return answer(chosen);
      if (chosen === null) return ambiguous();
    }
  }
  const result = await mainLane();
  if (result.consumed) {
    await note();
    await notForTheReminder();
    return result;
  }
  const askers = views.filter((v) => v.asking);
  if (!main && askers.length === 1) return answer(askers[0]);
  if (!main && askers.length > 1) return ambiguous();
  await note(undefined, true);
  return result;
}

/** The follow-up's own question was answered; in a destination (sub)flow that answer is not a reply to the product. */
async function answerFollowUp(db: AdminClient, followUp: FlowRunRow, input: DispatchInboundInput, nodes: Map<string, FlowNodeRow>): Promise<DispatchInboundResult> {
  const lanes = await followUpConfig(db, input.accountId);
  const destination = Boolean(lanes) && isDestinationFlow(nodes.values(), lanes!);
  // Recorded before advancing: the same pass may judge "did they reply?" right after this answer.
  if (destination) await recordDestinationUse(db, { accountId: input.accountId, contactId: input.contactId, wamid: input.message.meta_message_id, runId: followUp.id });
  return handleReplyForActiveRun(db, followUp, input.message, nodes);
}

async function recordFollowUpEvidence(db: AdminClient, run: FlowRunRow, message: ParsedInbound, spontaneous: boolean): Promise<void> {
  const recorded = await logEventStrict(db, run.id, "reply_received", run.current_node_key, {
    meta_message_id: message.meta_message_id, reply_kind: message.kind, lane: "follow_up", ...(spontaneous ? { during_wait: true } : {}),
  });
  if (!recorded) {
    // Same rule as for any parked run: a reply that cannot be recorded stops what would have been sent on the strength of its absence.
    await logEvent(db, run.id, "error", run.current_node_key, { reason: "reply_not_recorded" });
    await endRun(db, run.id, "failed", "reply_not_recorded");
  }
}

// ============================================================
// Public entry point — the webhook calls this on every inbound.
// ============================================================

export async function dispatchInboundToFlows(
  input: DispatchInboundInput & { isFirstInboundMessage: boolean },
  // Internal: the follow-up path asks for what happens without it. Accounts without lanes never have a follow-up.
  // `queued`: the message comes from the contact's queue, whose turn is already held. `rethrow`: a failure must keep it there.
  opts: { mainLaneOnly?: boolean; busy?: boolean; queued?: boolean; rethrow?: boolean } = {},
): Promise<DispatchInboundResult> {
  const db = supabaseAdmin();
  // Claimed BEFORE the run is read, synchronously: two messages arriving together cannot both act on the same cursor.
  const localBusy = isContactBusy(input.accountId, input.contactId);
  const release = claimContact(input.accountId, input.contactId);
  const turn = await takeContactTurn(db, input.accountId, input.contactId, localBusy);
  const busy = opts.busy ?? turn.busy; // the follow-up path already asked for the turn
  let lanesInPlay = false;
  try {
    if (input.redelivery && !opts.queued && !opts.mainLaneOnly && (await wasQueued(db, input.accountId, input.message.meta_message_id))) {
      return { consumed: true, outcome: "duplicate_inbound_ignored" };
    }
    let active = await loadActiveRunsForContact(db, input.accountId, input.contactId);
    if (!opts.mainLaneOnly) {
      const lanes = await laneState(db, input.accountId);
      if (lanes.state === "on" && lanes.config.mode === "on") active = await settleReminderLane(db, input.accountId, active);
      // Unknown is not «off», and a lane account never sends without proof that it has the contact: the message waits.
      const mustWait = lanes.state === "unknown" || (lanes.state !== "off" && !turn.proven);
      if (opts.queued) {
        if (mustWait) throw new FlowTurnUnavailableError();
      } else if (mustWait || (lanes.state === "off" && (await hasQueuedMessages(db, input.accountId, input.contactId)))) {
        // The second case: something held during an outage goes first, also for an account that turned out to be off.
        lanesInPlay = true;
        const held = await holdInbound(db, input, active.main ?? active.followUp ?? active.reminder);
        if (held) return held;
      }
    }
    const activeRun = active.main;
    const beside = [active.followUp, active.reminder].filter((r): r is FlowRunRow => Boolean(r));
    lanesInPlay = lanesInPlay || beside.length > 0;
    if (beside.length && !opts.mainLaneOnly) {
      if (!opts.queued && turn.proven) {
        const queued = await queueBehindTheTurn(db, input, activeRun, beside, busy);
        if (queued) return queued;
      }
      return await dispatchBesideFollowUp(db, input, activeRun, beside, busy, opts);
    }

    // Idempotency — only matters if there's already a run for this
    // contact. For new runs, the partial unique index catches duplicate
    // starts at INSERT time.
    if (activeRun) {
      // Restricted (BSUID) contact: a run of a flow that is not authorized is neither advanced nor answered (the message is held, as before).
      if (input.restrictToFlowIds && !input.restrictToFlowIds.includes(activeRun.flow_id)) {
        return { consumed: false, flow_run_id: activeRun.id, outcome: "no_match" };
      }
      const dupe = await isDuplicateInbound(
        db,
        input.accountId,
        input.contactId,
        input.message.meta_message_id,
      );
      if (dupe) {
        return {
          consumed: true,
          flow_run_id: activeRun.id,
          outcome: "duplicate_inbound_ignored",
        };
      }
      // A run parked ONLY on a durable delay does not block a keyword that clearly selects ANOTHER flow; anything else (a plain reply, the same flow, an
      // ambiguous match, a run that is not parked) falls through to the behaviour below, unchanged.
      if (isReplaceableWaitingRun(activeRun) && input.message.kind === "text" && !(await keywordAutomationsPaused(db, input))) {
        const replaced = await tryReplaceWaitingRunByKeyword(db, activeRun, input);
        if (replaced) return replaced;
      }
      // One SELECT for the whole flow's nodes — advance loop is now
      // in-memory. See loadAllNodes.
      const nodes = await loadAllNodes(db, currentFlowIdOf(activeRun));
      if (activeRun.current_flow_id) {
        // The run sits inside a called flow: answer it only if every flow of the stack is still the one the call pinned.
        const { data: verdictData, error: verdictError } = await verifyRunStack(db, activeRun);
        const verdict = verdictData as { ok?: boolean; reason?: string } | null;
        if (verdictError || !verdict?.ok) {
          await logEvent(db, activeRun.id, "error", activeRun.current_node_key, { reason: "subflow_stack_invalid", code: verdictError ? "rpc_failed" : (verdict?.reason ?? "unknown") });
          await endRun(db, activeRun.id, "failed", "subflow_stack_invalid");
          return { consumed: false, flow_run_id: activeRun.id, outcome: "no_match" };
        }
      }
      const deferred = await tryDeferDestination(db, activeRun, input, nodes);
      if (deferred) return deferred;
      // Another call is sending for this contact and the cursor on record is still the question it came from: answering from it would send
      // the question or the whole branch again. Keep the evidence, act on nothing. (Any other cursor re-sends nothing: unchanged.)
      const staleQuestion = ["send_buttons", "send_list", "collect_input"].includes(nodes.get(activeRun.current_node_key ?? "")?.node_type ?? "");
      if (busy && !activeRun.wait_until && staleQuestion) {
        await logEvent(db, activeRun.id, "reply_received", activeRun.current_node_key, {
          meta_message_id: input.message.meta_message_id, reply_kind: input.message.kind, ignored_while_sending: true,
        });
        const policy = resolveFallbackPolicy((await loadFlow(db, activeRun.flow_id))?.fallback_policy);
        return { consumed: policy.on_unknown_reply !== "ignore", flow_run_id: activeRun.id, outcome: "waiting" };
      }
      const lanes = await followUpConfig(db, input.accountId);
      const answersDestination = Boolean(lanes) && isDestinationFlow(nodes.values(), lanes!);
      const answered = await handleReplyForActiveRun(db, activeRun, input.message, nodes);
      if (answersDestination && answered.consumed && answered.outcome !== "duplicate_inbound_ignored") {
        await recordDestinationUse(db, { accountId: input.accountId, contactId: input.contactId, wamid: input.message.meta_message_id, runId: activeRun.id });
      }
      return answered;
    }

    // No active run → look for a flow whose entry trigger matches.
    const flow = await findEntryFlow(
      db,
      input.accountId,
      input.message,
      input.isFirstInboundMessage,
      input.restrictToFlowIds,
      await keywordAutomationsPaused(db, input),
    );
    if (!flow || !flow.entry_node_id) {
      // Nothing is waiting and nothing starts: a tap may still answer a question whose run the 24 h sweep closed.
      return (await tryRecoverLateReply(db, input)) ?? { consumed: false, outcome: "no_match" };
    }
    const nodes = await loadAllNodes(db, flow.id);
    return await startNewRun(db, flow, input, nodes, opts.rethrow);
  } catch (err) {
    if (opts.rethrow || err instanceof FlowTurnUnavailableError) throw err;
    console.error(
      "[flows] dispatchInboundToFlows threw:",
      err instanceof Error ? err.message : err,
    );
    return { consumed: false, outcome: "no_match" };
  } finally {
    release();
    await turn.release();
    // A follow-up pass may have queued messages while it held the contact: handle them now rather than on the next cron pass.
    if (!opts.queued && !opts.mainLaneOnly && (lanesInPlay || lanePasses.delete(`${input.accountId}:${input.contactId}`))) {
      await drainQueuedMessages(db, input.accountId, input.contactId);
    }
  }
}

/** A lane account's message that could be neither sent nor stored: the caller must keep it and try again. */
export class FlowTurnUnavailableError extends Error {
  constructor() { super("flow_turn_unavailable"); }
}

/** Contacts this process has just started a follow-up lane run for. */
const lanePasses = new Set<string>();

/**
 * Stores a message that cannot be handled now. Null only when it may safely be handled right away instead (not stored, but the
 * turn is ours); throws when it can be neither stored nor handled, so the caller's durable retry keeps it.
 */
async function holdInbound(db: AdminClient, input: DispatchInboundInput & { isFirstInboundMessage: boolean }, active: FlowRunRow | null): Promise<DispatchInboundResult | null> {
  const wamid = input.message.meta_message_id;
  if (await isDuplicateInbound(db, input.accountId, input.contactId, wamid)) return null;
  const stored = await enqueueMessage(db, {
    account_id: input.accountId, contact_id: input.contactId, message_wamid: wamid, input,
    answers_run_id: null, answers_node_key: null, serves_destination: false, downstream: input.downstream ?? null,
  });
  if (stored) return { consumed: true, flow_run_id: active?.id, outcome: "queued" };
  throw new FlowTurnUnavailableError();
}

/**
 * A message that would SEND waits its turn when another pass has the contact, or when earlier messages are still waiting. One that
 * would only be recorded is handled at once, so a follow-up sees the reply immediately.
 */
async function queueBehindTheTurn(
  db: AdminClient,
  input: DispatchInboundInput & { isFirstInboundMessage: boolean },
  main: FlowRunRow | null,
  beside: FlowRunRow[],
  busy: boolean,
): Promise<DispatchInboundResult | null> {
  if (!busy && !(await hasQueuedMessages(db, input.accountId, input.contactId))) return null;
  const wamid = input.message.meta_message_id;
  if (await isDuplicateInbound(db, input.accountId, input.contactId, wamid)) return null;

  const questionOf = async (run: FlowRunRow) => {
    const node = (await loadAllNodes(db, currentFlowIdOf(run))).get(run.current_node_key ?? "");
    return !run.wait_until && node && ["send_buttons", "send_list", "collect_input"].includes(node.node_type) ? node : null;
  };
  const questions: FlowRunRow[] = [];
  let tapped: FlowRunRow | null = null;
  for (const run of beside) {
    const node = await questionOf(run);
    if (!node) continue;
    questions.push(run);
    if (input.message.kind === "interactive_reply" && matchReplyId(node, input.message.reply_id)) tapped ??= run;
  }
  const entry = tapped ? null : await findEntryFlow(db, input.accountId, input.message, input.isFirstInboundMessage, input.restrictToFlowIds, await keywordAutomationsPaused(db, input));
  const wouldSend = Boolean(tapped) || Boolean(entry)
    || (main ? !main.wait_until : questions.length > 0 || input.message.kind === "interactive_reply");
  if (!wouldSend) return null;

  const mainAnswered = main && !tapped && (await questionOf(main)) ? main : null;
  const answers = tapped ?? mainAnswered ?? (!main && questions.length === 1 ? questions[0] : null);
  // Which flow will actually take it: the question it answers, or the one it starts when nothing else is active.
  const taker = answers ? currentFlowIdOf(answers) : !main && entry ? entry.id : null;
  const lanes = taker ? await followUpConfig(db, input.accountId) : null;
  const servesDestination = Boolean(taker && lanes && isDestinationFlow((await loadAllNodes(db, taker)).values(), lanes));
  const stored = await enqueueMessage(db, {
    account_id: input.accountId, contact_id: input.contactId, message_wamid: wamid, input,
    answers_run_id: answers?.id ?? null, answers_node_key: answers?.current_node_key ?? null, serves_destination: servesDestination,
    downstream: input.downstream ?? null,
  });
  if (stored) return { consumed: true, flow_run_id: (main ?? beside[0])?.id, outcome: "queued" };
  // With the turn proven, handling it now is safe (another pass has been serialised). Without proof it is not.
  if (!(await takeTurnProof(db, input.accountId, input.contactId))) throw new FlowTurnUnavailableError();
  return null;
}

/** True when the database confirms the contact is ours right now. */
async function takeTurnProof(db: AdminClient, accountId: string, contactId: string): Promise<boolean> {
  const turn = await takeContactTurn(db, accountId, contactId, false);
  const proven = turn.proven;
  await turn.release();
  return proven;
}

async function queuedFlowStage(db: AdminClient, queued: QueuedMessage): Promise<boolean> {
  const input = queued.input as DispatchInboundInput & { isFirstInboundMessage: boolean };
  // It was sent while that question was on screen and the run has since moved on by itself: it answers nothing now.
  if (queued.answers_run_id) {
    const { data } = await db.from("flow_runs").select("status, current_node_key").eq("id", queued.answers_run_id).maybeSingle();
    const run = data as { status?: string; current_node_key?: string | null } | null;
    if (run?.status === "active" && run.current_node_key !== queued.answers_node_key) {
      await logEvent(db, queued.answers_run_id, "reply_received", queued.answers_node_key, { meta_message_id: queued.message_wamid, reply_kind: input.message.kind, ignored_while_sending: true });
      return true;
    }
  }
  return (await dispatchInboundToFlows(input, { queued: true, busy: false, rethrow: true })).consumed;
}

/** A flow stage cut by a crash: a run started by the message used it; any other trace cannot say; no trace means untouched. */
async function queuedFlowEvidence(db: AdminClient, queued: QueuedMessage): Promise<"used" | "untouched" | "unknown"> {
  const { data: runs, error } = await db.from("flow_runs").select("id").eq("account_id", queued.account_id).eq("contact_id", queued.contact_id);
  if (error) throw new Error("queued_evidence_unavailable");
  const ids = (runs as Array<{ id: string }> | null ?? []).map((r) => r.id);
  if (!ids.length) return "untouched";
  const { data, error: eventError } = await db.from("flow_run_events").select("event_type").in("flow_run_id", ids).filter("payload->>meta_message_id", "eq", queued.message_wamid);
  if (eventError) throw new Error("queued_evidence_unavailable");
  const types = (data as Array<{ event_type: string }> | null ?? []).map((e) => e.event_type);
  return types.includes("started") ? "used" : types.length ? "unknown" : "untouched";
}

function drainQueuedMessages(db: AdminClient, accountId: string, contactId: string): Promise<number> {
  const stages: QueueStages = {
    ready: async () => (await laneState(db, accountId)).state !== "unknown",
    flows: (m) => queuedFlowStage(db, m),
    flowsEvidence: (m) => queuedFlowEvidence(db, m),
    automations: (m) => runQueuedAutomations(m.account_id, m.contact_id, m.downstream!),
    ai: (m) => runQueuedAiReply(m.account_id, m.contact_id, m.downstream!),
  };
  return drainContactQueue(db, accountId, contactId, stages).catch((err) => {
    console.error("[flows] queue drain failed:", err instanceof Error ? err.message : "error");
    return 0;
  });
}

/** Backstop for the cron: queues left by a process that died or by a walker that does not drain (manual start, recovery). */
export async function drainDueFlowInbound(limit = 25): Promise<{ contacts: number; handled: number }> {
  const db = supabaseAdmin();
  const contacts = await contactsWithQueuedMessages(db, limit);
  let handled = 0;
  for (const c of contacts) handled += await drainQueuedMessages(db, c.accountId, c.contactId);
  return { contacts: contacts.length, handled };
}

async function handleReplyForActiveRun(
  db: AdminClient,
  run: FlowRunRow,
  message: ParsedInbound,
  nodes: Map<string, FlowNodeRow>,
): Promise<DispatchInboundResult> {
  // Note: we intentionally do NOT persist the raw customer text. A
  // `collect_input` prompt that asks "what's your card number?" would
  // otherwise leave the PAN sitting in flow_run_events.payload forever,
  // visible to anyone with access to the runs viewer or the events
  // table. Length is enough for "did they actually reply?" debugging;
  // for the captured value itself, the `node_entered` event already
  // records `captured_key` + `captured_length` after the var is stored.
  const replyPayload = {
    meta_message_id: message.meta_message_id,
    reply_kind: message.kind,
    reply_id: message.kind === "interactive_reply" ? message.reply_id : null,
    text_length: message.kind === "text" ? message.text.length : null,
    // The marker the subflow reply policy (and the P7 history) rely on: a reply that arrived while the run was parked.
    ...(run.wait_until ? { during_wait: true } : {}),
  };
  if (run.wait_until) {
    // A spontaneous reply must be on record: later sends decide from it. If it cannot be recorded, fail closed (no follow-up);
    // the message itself is already in the Inbox and remains available to everything else.
    if (!(await logEventStrict(db, run.id, "reply_received", run.current_node_key, replyPayload))) {
      await logEvent(db, run.id, "error", run.current_node_key, { reason: "reply_not_recorded" });
      await endRun(db, run.id, "failed", "reply_not_recorded");
      return { consumed: false, flow_run_id: run.id, outcome: "no_match" };
    }
  } else {
    await logEvent(db, run.id, "reply_received", run.current_node_key, replyPayload);
  }

  // The run is parked on a durable wait. A reply is NOT an answer to anything: no reprompt, no handoff, no fallback
  // (which could exhaust and end the run). The message itself is already stored for the Inbox and the agents by the
  // webhook; here it is only recorded on the run. The flow does not claim the message (consumed: false), so other
  // automations treat it like any inbound.
  if (run.wait_until) {
    return { consumed: false, flow_run_id: run.id, outcome: "waiting" };
  }

  if (!run.current_node_key) {
    // Defensive — a run with status='active' but no current node is
    // malformed. Fail the run rather than spin.
    await endRun(db, run.id, "failed", "active_run_missing_current_node");
    return {
      consumed: true,
      flow_run_id: run.id,
      outcome: "no_match",
    };
  }

  const currentNode = nodes.get(run.current_node_key) ?? null;
  if (!currentNode) {
    await endRun(db, run.id, "failed", "current_node_not_found");
    return { consumed: true, flow_run_id: run.id, outcome: "no_match" };
  }

  // Two ways a reply can advance:
  //   1. Interactive button/list tap on a send_buttons/send_list node.
  //   2. Text reply on a collect_input node — capture into vars.
  //
  // Everything else falls through to the fallback policy below.
  let matched: string | null = null;
  if (
    message.kind === "interactive_reply" &&
    (currentNode.node_type === "send_buttons" ||
      currentNode.node_type === "send_list")
  ) {
    matched = matchReplyId(currentNode, message.reply_id);
  } else if (
    message.kind === "text" &&
    currentNode.node_type === "collect_input"
  ) {
    const cfg = currentNode.config as unknown as CollectInputNodeConfig;
    const captured = message.text.trim();
    if (captured.length > 0 && cfg.var_key) {
      // Persist captured value + reset reprompt count atomically.
      const newVars = { ...run.vars, [cfg.var_key]: captured };
      const { error: capErr } = await db
        .from("flow_runs")
        .update({
          vars: newVars,
          reprompt_count: 0,
        })
        .eq("id", run.id);
      if (!capErr) {
        // Mirror the UPDATE in-memory so downstream interpolation in
        // the advance loop sees the captured var without us having to
        // re-SELECT the whole row.
        run.vars = newVars;
        run.reprompt_count = 0;
        await logEvent(db, run.id, "node_entered", currentNode.node_key, {
          captured_key: cfg.var_key,
          captured_length: captured.length,
        });
        matched = cfg.next_node_key;
      }
    }
  }

  if (matched) {
    // Reset reprompt count on a successful match. Skip the write when
    // already 0 — the collect_input capture branch above already
    // zeroed it, and interactive-reply matches against a fresh run
    // (post-prior-reset) are also already 0. The previous re-read of
    // the whole row was needed only because we weren't mirroring the
    // capture UPDATE into the in-memory `run`; now that we do, the
    // local copy is the source of truth.
    if (run.reprompt_count !== 0) {
      const { error } = await db
        .from("flow_runs")
        .update({ reprompt_count: 0 })
        .eq("id", run.id);
      if (!error) run.reprompt_count = 0;
    }
    const outcome = await advanceFromNodeKey(db, run, matched, nodes);
    return {
      consumed: true,
      flow_run_id: run.id,
      outcome: outcome.outcome,
    };
  }

  // No match → fallback. Apply the policy.
  const policy = resolveFallbackPolicy(
    (await loadFlow(db, run.flow_id))?.fallback_policy,
  );
  const newReprompts = run.reprompt_count + 1;
  await db
    .from("flow_runs")
    .update({ reprompt_count: newReprompts })
    .eq("id", run.id);

  const action = decideFallback({ policy, reprompt_count: newReprompts });
  await logEvent(db, run.id, "fallback_fired", run.current_node_key, {
    action: action.type,
    reprompt_count: newReprompts,
  });
  if (action.type === "ignore") {
    // Don't consume — let automations have a shot at it.
    return { consumed: false, flow_run_id: run.id, outcome: "no_match" };
  }
  if (action.type === "reprompt") {
    // Re-send the same prompt. Same node, no current_node_key change. Like every other send, the intent is durable first: if it
    // cannot be written the prompt is not re-sent (recordSendIntent ends the run as failed).
    if (
      (currentNode.node_type === "send_buttons" || currentNode.node_type === "send_list" || currentNode.node_type === "collect_input") &&
      !(await recordSendIntent(db, run, currentNode.node_key, currentNode.node_type, { reprompt: true }))
    ) {
      return { consumed: true, flow_run_id: run.id, outcome: "fallback_fired" };
    }
    if (currentNode.node_type === "send_buttons" || currentNode.node_type === "send_list") {
      try {
        if (currentNode.node_type === "send_buttons") {
          await sendButtonsAndSuspend(db, run, currentNode);
        } else {
          await sendListAndSuspend(db, run, currentNode);
        }
      } catch (err) {
        if (!(err instanceof ContactBlockedError)) throw err;
        await endRunForContactBlocked(db, run.id, currentNode.node_key, sendGuardReason(err));
        return { consumed: true, flow_run_id: run.id, outcome: "completed" };
      }
    } else if (currentNode.node_type === "collect_input") {
      // Customer typed something we couldn't accept (empty after trim,
      // or var_key missing — rare). Re-send the prompt so they try again.
      const cfg = currentNode.config as unknown as CollectInputNodeConfig;
      try {
        await engineSendText({
          accountId: run.account_id,
    userId: run.user_id,
          conversationId: run.conversation_id!,
          contactId: run.contact_id!,
          flowRunId: run.id,
          text: await renderFlowText(db, run, cfg.prompt_text),
        });
      } catch (err) {
        await logEvent(db, run.id, "error", currentNode.node_key, {
          reason: "reprompt_send_failed",
          detail: err instanceof Error ? err.message : String(err),
          diag: describeSendError(err),
        });
      }
    }
    return { consumed: true, flow_run_id: run.id, outcome: "fallback_fired" };
  }
  if (action.type === "handoff") {
    if (run.conversation_id) {
      await updateHandoffConversation(db, run.conversation_id, { status: "pending", updated_at: new Date().toISOString() });
    }
    await logEvent(db, run.id, "handoff", run.current_node_key, {
      reason: "fallback_exhausted",
    });
    await endRun(db, run.id, "handed_off", "fallback_exhausted");
    return { consumed: true, flow_run_id: run.id, outcome: "handed_off" };
  }
  // action.type === 'end'
  await endRun(db, run.id, "completed", "fallback_exhausted_end");
  return { consumed: true, flow_run_id: run.id, outcome: "completed" };
}

/**
 * The one shared "create + start" path for a flow_run, used by BOTH
 * the inbound auto-trigger (`startNewRun` below) and the manual Inbox
 * start action (`startFlowManually`). Everything that must never be
 * duplicated between those two entry points lives here: the
 * `vars.contact_name` seed, the INSERT (with its 23505 race handling),
 * the `started` audit event, the `execution_count` bump, and kicking
 * off `advanceFromNodeKey`.
 *
 * `startedEventPayloadExtra` is the only thing that differs between
 * callers — inbound logs `meta_message_id`, manual logs
 * `trigger_source`/`initiated_by_user_id` instead. Neither caller may
 * fabricate the other's fields.
 */
/**
 * The lane of a run about to be created. A product flow is the follow-up; while another one is in place it starts as
 * `follow_up_pending` and only replaces it once it has actually sent something (decision: never close the old one for a new one that
 * cannot serve the customer). Same product by reliable identity: the one in place is kept.
 */
async function assignFollowUpLane(
  db: AdminClient,
  lanes: FollowUpConfig,
  flow: FlowRow,
  contactId: string,
  nodes: Map<string, FlowNodeRow>,
): Promise<{ lane?: "follow_up" | "follow_up_pending" | "reminder"; kept?: boolean }> {
  if (lanes.mode !== "on") return {};
  if (!isProductFlow(nodes.values(), lanes)) {
    if (!(await paymentReminderFlows(db, flow.account_id)).has(flow.id)) return {};
    lanePasses.add(`${flow.account_id}:${contactId}`);
    const { reminder } = await loadActiveRunsForContact(db, flow.account_id, contactId);
    if (!reminder) return { lane: "reminder" };
    // One reminder at a time: the one running is never closed to make room.
    await logEvent(db, reminder.id, "node_entered", reminder.current_node_key, { reason: "reminder_kept", requested_flow_id: flow.id });
    return { kept: true };
  }
  lanePasses.add(`${flow.account_id}:${contactId}`);
  const { followUp } = await loadActiveRunsForContact(db, flow.account_id, contactId);
  if (!followUp) return { lane: "follow_up" };
  const current = await loadAllNodes(db, followUp.flow_id);
  if (sameProduct({ flowId: followUp.flow_id, nodes: current.values() }, { flowId: flow.id, nodes: nodes.values() }, lanes.productFieldId)) {
    await logEvent(db, followUp.id, "node_entered", followUp.current_node_key, { reason: "followup_kept_same_product", requested_flow_id: flow.id });
    return { kept: true };
  }
  return { lane: "follow_up_pending" };
}

/**
 * A marked payment reminder is never swapped out by another flow, whatever lane it is in and whatever the lane mode: it is protected from its
 * start, not once another message moves it. Only an account proven off keeps the old replacement rule; an unreadable switch is not proof.
 */
async function isProtectedReminder(db: AdminClient, run: FlowRunRow): Promise<boolean> {
  if ((await laneState(db, run.account_id)).state === "off") return false;
  return isMarked(run, await paymentReminderFlows(db, run.account_id));
}

async function goesToReminderLane(db: AdminClient, flow: FlowRow, nodes: Map<string, FlowNodeRow>): Promise<boolean> {
  const lanes = await followUpConfig(db, flow.account_id);
  return lanes?.mode === "on" && !isProductFlow(nodes.values(), lanes) && (await paymentReminderFlows(db, flow.account_id)).has(flow.id);
}

/** A marked run started before the mark, or before the lanes were on, moves to the reminder lane so nothing replaces it. */
async function settleReminderLane(db: AdminClient, accountId: string, active: ActiveRuns): Promise<ActiveRuns> {
  const run = active.main;
  if (!run || active.reminder || !isMarked(run, await paymentReminderFlows(db, accountId))) return active;
  const { data, error } = await db.from("flow_runs").update({ lane: "reminder" }).eq("id", run.id).eq("account_id", accountId).eq("status", "active").select("id");
  if (error || !(data as unknown[] | null)?.length) return active;
  return { ...active, main: null, reminder: Object.assign(run, { lane: "reminder" }) };
}

/** Replaces the old follow-up only when the event log proves the new run sent something; otherwise records why it was kept. */
async function promoteIfSent(db: AdminClient, run: FlowRunRow): Promise<void> {
  const { count, error } = await db.from("flow_run_events").select("id", { count: "exact", head: true }).eq("flow_run_id", run.id).eq("event_type", "message_sent");
  if (!error && (count ?? 0) > 0) {
    const { error: promoteError } = await db.rpc("flow_followup_promote", { p_account: run.account_id, p_contact: run.contact_id, p_run: run.id });
    if (promoteError) console.error("[flows] follow-up promotion failed:", promoteError.code ?? "error");
    return;
  }
  const { followUp } = await loadActiveRunsForContact(db, run.account_id, run.contact_id!);
  if (followUp) await logEvent(db, followUp.id, "error", followUp.current_node_key, { reason: "followup_replacement_not_served", requested_flow_id: run.flow_id });
}

async function createAndStartFlowRun(
  db: AdminClient,
  flow: FlowRow,
  contactId: string,
  conversationId: string | null,
  nodes: Map<string, FlowNodeRow>,
  startedEventPayloadExtra: Record<string, unknown>,
  // Late-reply recovery only: start at the node the tapped option leads to, keeping the values the expired run had collected.
  resume?: { nodeKey: string; vars: Record<string, unknown> },
): Promise<
  | { kind: "started"; run: FlowRunRow; advanceOutcome: string }
  | { kind: "duplicate_active_run" }
  | { kind: "draining" }
  | { kind: "insert_error"; message: string }
> {
  // Seed `vars.contact_name` so an authored flow can write
  // "Hola estimado {{vars.contact_name}} 🤗" without first asking the
  // customer for their name. Account-scoped (`flow.account_id`, the
  // SAME tenancy key the run itself is created under just below) —
  // required defense-in-depth: this runs under service_role, which
  // bypasses RLS, so a query scoped by contact id alone could read
  // another account's contact if `contactId` were ever wrong.
  // Never trusts anything from the inbound payload itself — the name
  // comes only from our own `contacts` table.
  const { data: contactRow } = await db
    .from("contacts")
    .select("name")
    .eq("id", contactId)
    .eq("account_id", flow.account_id)
    .maybeSingle();
  const contactName =
    (contactRow as { name?: string | null } | null)?.name?.trim() || "";

  const known = await laneState(db, flow.account_id);
  if (known.state === "unknown") throw new FlowTurnUnavailableError(); // which lane it belongs to cannot be decided: start nothing
  const lanes = known.state === "on" ? known.config : null;
  const assigned = lanes ? await assignFollowUpLane(db, lanes, flow, contactId, nodes) : null;
  if (assigned?.kept) return { kind: "duplicate_active_run" }; // same product: the follow-up in place stays as it is

  // INSERT — partial unique index `idx_one_active_run_per_contact`
  // catches concurrent inserts with 23505. We catch and report it as
  // a controlled conflict, never a thrown 500.
  const { data: inserted, error: insErr } = await db
    .from("flow_runs")
    .insert({
      flow_id: flow.id,
      // Tenancy: NOT NULL post-017. The partial unique index
      // `idx_one_active_run_per_contact` is over (account_id,
      // contact_id) WHERE status='active', so two accounts sharing
      // a contact phone number each run their own flows independently.
      account_id: flow.account_id,
      // Audit: preserves the flow's author on the run row for log
      // attribution — NEVER the caller who dispatched/started it.
      user_id: flow.user_id,
      contact_id: contactId,
      conversation_id: conversationId,
      status: "active",
      current_node_key: resume?.nodeKey ?? flow.entry_node_id,
      // Only this one predefined var — collect_input's capture merges
      // (`{ ...run.vars, [var_key]: captured }`), so this survives
      // every later variable a flow captures.
      vars: { contact_name: contactName, ...resume?.vars },
      ...(assigned?.lane ? { lane: assigned.lane } : {}), // accounts without lanes insert exactly what they always did
    })
    .select("*")
    .maybeSingle();
  if (insErr) {
    // 23505 = unique_violation → someone else already started a run
    // for this contact (a racing webhook, or a racing manual start).
    const msg = insErr.message ?? "";
    if (msg.includes("flow_lane_draining")) return { kind: "draining" };
    if (msg.includes("23505") || msg.includes("duplicate key")) {
      return { kind: "duplicate_active_run" };
    }
    console.error("[flows] createAndStartFlowRun insert error:", insErr.message);
    return { kind: "insert_error", message: insErr.message };
  }
  const run = inserted as FlowRunRow;
  await logEvent(db, run.id, "started", resume?.nodeKey ?? flow.entry_node_id, {
    flow_id: flow.id,
    trigger_type: flow.trigger_type,
    ...startedEventPayloadExtra,
  });
  // Bump the flow's execution counter — used by the builder UI to
  // surface "X runs since activation" on the flow card.
  //
  // Atomic RPC (migration 012) rather than read-modify-write: two
  // concurrent starts for different contacts on the same flow would
  // otherwise both read N and both write N+1, losing a count. Mirrors
  // the automations engine's use of
  // `increment_automation_execution_count` (migration 007).
  const { error: incErr } = await db.rpc("increment_flow_execution_count", {
    p_flow_id: flow.id,
  });
  if (incErr) {
    // Non-fatal — the run itself succeeded; only the counter is off.
    console.error("[flows] execution_count rpc error:", incErr.message);
  }

  const inboundWamid = startedEventPayloadExtra.meta_message_id;
  if (lanes && typeof inboundWamid === "string" && isDestinationFlow(nodes.values(), lanes)) {
    await recordDestinationUse(db, { accountId: flow.account_id, contactId, wamid: inboundWamid, runId: run.id });
  }

  // Run the advance loop starting from the entry node.
  const outcome = await advanceFromNodeKey(db, run, resume?.nodeKey ?? flow.entry_node_id!, nodes);
  // ROS-09A: a destination asked for during a product flow is served as soon as it finishes (the database checks that it really did).
  const settings = await deferredDestinationSettings(db, flow.account_id);
  if (settings && isProductFlow(nodes.values(), settings)) await serveDeferredDestination(db, flow.account_id, contactId);
  return { kind: "started", run, advanceOutcome: outcome.outcome };
}

/**
 * FLOW-01 (see late-reply.ts). Returns null whenever the message must be treated exactly as before: feature off, not a tap, a
 * restricted (BSUID) contact, a tap on something no run of this contact sent, or any reason not to recover. Once the expired run is
 * claimed the message is consumed, whatever happens next, so nothing else answers it too and nothing is sent twice.
 */
async function tryRecoverLateReply(db: AdminClient, input: DispatchInboundInput): Promise<DispatchInboundResult | null> {
  const { message, accountId, contactId, conversationId } = input;
  if (message.kind !== "interactive_reply" || !message.context_message_id || input.restrictToFlowIds) return null;
  if (!isLateReplyRecoveryEnabled(accountId)) return null;
  const trace = { meta_message_id: message.meta_message_id, prompt_whatsapp_message_id: message.context_message_id, reply_id: message.reply_id };
  const rejected = async (runId: string, nodeKey: string, code: string) => {
    await logEvent(db, runId, "node_entered", nodeKey, { reason: "late_reply_rejected", code, ...trace });
    console.warn("[flows] late reply not recovered:", JSON.stringify({ code, flow_run_id: runId }));
    return null;
  };

  let claimed: { runId: string } | null = null;
  try {
    const decision = await assessLateReply(db, {
      accountId, contactId, conversationId,
      replyId: message.reply_id, metaMessageId: message.meta_message_id, contextMessageId: message.context_message_id,
    });
    if (decision.kind === "not_applicable") return null;
    if (decision.kind === "duplicate") return { consumed: true, outcome: "duplicate_inbound_ignored" };
    if (decision.kind === "rejected") return rejected(decision.runId, decision.nodeKey, decision.code);

    const { expired, flow, nodes, promptNodeKey, nextNodeKey, vars } = decision.plan;
    if (!(await claimExpiredRun(db, accountId, expired.id))) return rejected(expired.id, promptNodeKey, "claim_lost");
    claimed = { runId: expired.id };
    await logEvent(db, expired.id, "reply_received", promptNodeKey, { ...trace, reply_kind: message.kind, late: true });

    const result = await createAndStartFlowRun(
      db, flow, contactId, conversationId, nodes,
      {
        meta_message_id: message.meta_message_id,
        trigger_source: "late_reply",
        recovered_from_run_id: expired.id,
        // A called flow is continued on its own; the caller is not resumed.
        ...(expired.current_flow_id ? { caller_not_resumed: expired.flow_id } : {}),
      },
      { nodeKey: nextNodeKey, vars },
    );
    if (result.kind !== "started") {
      await releaseExpiredRun(db, accountId, expired.id);
      return rejected(expired.id, promptNodeKey, result.kind);
    }
    await logEvent(db, expired.id, "node_entered", promptNodeKey, { reason: "late_reply_recovered", new_flow_run_id: result.run.id, next_node_key: nextNodeKey, outcome: result.advanceOutcome, ...trace });
    console.log("[flows] late reply recovered:", JSON.stringify({ flow_run_id: expired.id, new_flow_run_id: result.run.id, outcome: result.advanceOutcome }));
    return {
      consumed: true,
      flow_run_id: result.run.id,
      outcome: result.advanceOutcome === "advanced" ? "started" : (result.advanceOutcome as DispatchInboundResult["outcome"]),
    };
  } catch (err) {
    console.error("[flows] late reply recovery failed:", err instanceof Error ? err.message : err);
    if (!claimed) return null;
    await logEvent(db, claimed.runId, "error", null, { reason: "late_reply_failed", detail: err instanceof Error ? err.message : String(err), ...trace });
    return { consumed: true, flow_run_id: claimed.runId, outcome: "no_match" };
  }
}

async function startNewRun(
  db: AdminClient,
  flow: FlowRow,
  input: DispatchInboundInput,
  nodes: Map<string, FlowNodeRow>,
  retryOnInsertError = false,
): Promise<DispatchInboundResult> {
  const result = await createAndStartFlowRun(
    db,
    flow,
    input.contactId,
    input.conversationId,
    nodes,
    { meta_message_id: input.message.meta_message_id },
  );
  if (result.kind === "duplicate_active_run") {
    return { consumed: true, outcome: "duplicate_inbound_ignored" };
  }
  // The account is leaving lanes and this contact already has a run: nothing starts, and the later stages may take the message.
  if (result.kind === "draining") return { consumed: false, outcome: "no_match" };
  if (result.kind === "insert_error") {
    if (retryOnInsertError) throw new Error("flow_run_insert_failed"); // queued: keep it, do not hand it to the later stages
    return { consumed: false, outcome: "no_match" };
  }
  return {
    consumed: true,
    flow_run_id: result.run.id,
    outcome:
      result.advanceOutcome === "advanced" ? "started" : (result.advanceOutcome as DispatchInboundResult["outcome"]),
  };
}

// ============================================================
// Manual start — "Iniciar Flow" from the Inbox. A human agent
// picked the flow explicitly, so there is no trigger to match: this
// bypasses `findEntryFlow` entirely and reuses `createAndStartFlowRun`
// for everything after the flow is resolved. Any `status=active`
// flow is eligible regardless of `trigger_type` (keyword/manual/
// first_inbound_message) — only `draft`/`archived` are rejected.
// ============================================================

export interface StartFlowManuallyArgs {
  accountId: string;
  initiatedByUserId: string;
  flowId: string;
  conversationId: string;
  /** A start nobody is watching (order closed): it never replaces a running flow, and the run records where it came from. */
  automatic?: { triggerSource: string };
}

export type StartFlowManuallyResult =
  | { outcome: "started"; flow_run_id: string; flow_id: string; flow_name: string; replaced_flow_run_id?: string }
  // P1 bug #2 (docs/P1_DUPLICATE_CHATS_AUDIT.md) — the run WAS created
  // and DID execute (it's preserved for audit — see the flow_run_id),
  // but its first advance ended in `status='failed'` before ever
  // suspending. Deliberately narrow: only a genuine `failed` status
  // maps here. `completed` (an immediate `end` node), `handed_off`,
  // and `paused_by_agent` (e.g. a contact-blocked race) are all still
  // legitimate "started" outcomes — see startFlowManually below.
  | {
      outcome: "run_failed_immediately";
      flow_run_id: string;
      flow_id: string;
      flow_name: string;
    }
  | { outcome: "flow_not_found" }
  | { outcome: "flow_not_active" }
  | { outcome: "conversation_not_found" }
  | { outcome: "contact_not_found" }
  | { outcome: "contact_blocked" }
  /** Follow-up lanes: another flow is sending to this contact (or the turn cannot be confirmed). Nothing was started. */
  | { outcome: "contact_busy" }
  | { outcome: "bsuid_flow_not_authorized" }
  | { outcome: "contact_recipient_unavailable" }
  | {
      outcome: "active_flow_exists";
      active_flow_run_id?: string;
      active_flow_id?: string;
      active_flow_name?: string;
    }
  | { outcome: "error"; message: string };

export async function startFlowManually(
  args: StartFlowManuallyArgs,
): Promise<StartFlowManuallyResult> {
  const { accountId, initiatedByUserId, flowId, conversationId } = args;
  const db = supabaseAdmin();

  // Flow — scoped by id AND account_id in the SAME query, so a
  // cross-account flow id and a genuinely-missing one are
  // indistinguishable from the caller's point of view (never reveal
  // cross-tenant existence).
  const { data: flowData, error: flowErr } = await db
    .from("flows")
    .select("*")
    .eq("id", flowId)
    .eq("account_id", accountId)
    .maybeSingle();
  if (flowErr) {
    console.error("[flows] startFlowManually flow lookup error:", flowErr.message);
    return { outcome: "error", message: flowErr.message };
  }
  if (!flowData) {
    return { outcome: "flow_not_found" };
  }
  const flow = flowData as FlowRow;
  if (flow.status !== "active" || !flow.entry_node_id) {
    return { outcome: "flow_not_active" };
  }

  // Conversation — same account-scoping discipline. `contact_id` is
  // derived from here server-side; the caller never gets to supply a
  // contact id directly.
  const { data: conversationData, error: convErr } = await db
    .from("conversations")
    .select("id, contact_id, account_id")
    .eq("id", conversationId)
    .eq("account_id", accountId)
    .maybeSingle();
  if (convErr) {
    console.error("[flows] startFlowManually conversation lookup error:", convErr.message);
    return { outcome: "error", message: convErr.message };
  }
  const conversation = conversationData as
    | { id: string; contact_id: string | null; account_id: string }
    | null;
  if (!conversation || !conversation.contact_id) {
    return { outcome: "conversation_not_found" };
  }

  // Contact — confirm it too belongs to this account (defense-in-depth
  // against a stale/forged conversation row), never trust the id alone.
  const { data: contactData, error: contactErr } = await db
    .from("contacts")
    .select("id, blocked, phone")
    .eq("id", conversation.contact_id)
    .eq("account_id", accountId)
    .maybeSingle();
  if (contactErr) {
    console.error("[flows] startFlowManually contact lookup error:", contactErr.message);
    return { outcome: "error", message: contactErr.message };
  }
  if (!contactData) {
    return { outcome: "contact_not_found" };
  }
  const typedContact = contactData as { id: string; blocked: boolean; phone: string | null };
  // A blocked contact must never get a Flow started for them manually,
  // even from a stale Inbox tab that still shows the picker.
  if (typedContact.blocked) {
    return { outcome: "contact_blocked" };
  }
  const contactId = typedContact.id;
  try {
    await resolveContactTarget(db, accountId, typedContact, { origin: "flow_preflight", flowId: flow.id });
  } catch (err) {
    if (err instanceof ContactRecipientUnavailableError) return { outcome: "contact_recipient_unavailable" };
    if (err instanceof BsuidSendBlockedError && (err.code === "bsuid_flow_not_authorized" || err.code === "bsuid_disabled")) return { outcome: "bsuid_flow_not_authorized" };
    const message = err instanceof Error ? err.message : "recipient preflight failed";
    console.error("[flows] startFlowManually recipient preflight error:", message);
    return { outcome: "error", message };
  }

  const lanes = await laneState(db, accountId);
  if (lanes.state === "unknown") return { outcome: "contact_busy" };
  if (lanes.state === "off") return startManualRun(db, args, { ...flow, entry_node_id: flow.entry_node_id }, contactId);
  // Lanes: a person is watching, so this does not queue; it starts only with the contact to itself.
  const busyHere = isContactBusy(accountId, contactId);
  const release = claimContact(accountId, contactId);
  const turn = await takeContactTurn(db, accountId, contactId, busyHere);
  let result: StartFlowManuallyResult;
  try {
    result = turn.busy || !turn.proven ? { outcome: "contact_busy" } : await startManualRun(db, args, { ...flow, entry_node_id: flow.entry_node_id }, contactId);
  } finally {
    release();
    await turn.release();
  }
  if (result.outcome !== "contact_busy") await drainQueuedMessages(db, accountId, contactId);
  return result;
}

async function startManualRun(db: AdminClient, args: StartFlowManuallyArgs, flow: FlowRow & { entry_node_id: string }, contactId: string): Promise<StartFlowManuallyResult> {
  const { accountId, initiatedByUserId, conversationId } = args;
  // Never auto-replace an active run. Pre-check gives a clean,
  // informative conflict in the common case; the DB's partial unique
  // index (checked again below via 23505) is the last line of defense
  // against a genuine race.
  const lanesOn = (await followUpConfig(db, accountId))?.mode === "on";
  const current = lanesOn ? await settleReminderLane(db, accountId, await loadActiveRunsForContact(db, accountId, contactId)) : null;
  // A payment reminder starts beside whatever the contact has; only another reminder is a conflict (found at insert).
  const asReminder = lanesOn && (await goesToReminderLane(db, flow, await loadAllNodes(db, flow.id)));
  const existingActive = asReminder ? null : current ? current.main : await loadActiveRunForContact(db, accountId, contactId);
  const activeConflict = async (run: FlowRunRow): Promise<StartFlowManuallyResult> => {
    const activeFlow = await loadFlow(db, run.flow_id);
    return {
      outcome: "active_flow_exists",
      active_flow_run_id: run.id,
      active_flow_id: run.flow_id,
      active_flow_name: activeFlow?.name,
    };
  };
  // Only a run parked on a durable delay, and only for a DIFFERENT flow, may be replaced; every other active run keeps the conflict.
  const replacing = !args.automatic && existingActive && existingActive.flow_id !== flow.id && isReplaceableWaitingRun(existingActive) && !(await isProtectedReminder(db, existingActive)) ? existingActive : null;
  if (existingActive && !replacing) return activeConflict(existingActive);

  const nodes = await loadAllNodes(db, flow.id);
  // The new flow is validated BEFORE the parked run is touched: an unusable flow leaves the contact exactly as it was.
  if (replacing && !nodes.has(flow.entry_node_id)) return { outcome: "flow_not_active" };
  const startedExtra = { trigger_source: args.automatic?.triggerSource ?? "manual", initiated_by_user_id: initiatedByUserId };
  const created = replacing
    ? await replaceWaitingRunAndStart(db, replacing, "replaced_by_manual_flow", flow, contactId, conversationId, nodes, startedExtra)
    : await createAndStartFlowRun(db, flow, contactId, conversationId, nodes, startedExtra);
  // The parked run stopped being parked between the read and the swap (a worker claimed it, or another start won): nothing was changed.
  if (created.kind === "stale") {
    const current = await loadActiveRunForContact(db, accountId, contactId);
    return current ? activeConflict(current) : { outcome: "error", message: "Waiting run changed during the replacement" };
  }
  const result = created;

  if (result.kind === "duplicate_active_run" || result.kind === "draining") {
    // Lost the race despite the pre-check — recover conflict details
    // best-effort so the caller still gets a useful message.
    const active = await loadActiveRunsForContact(db, accountId, contactId);
    const raced = asReminder ? active.reminder : active.main ?? active.followUp ?? active.reminder; // the follow-up: the same product is already being followed
    const racedFlow = raced ? await loadFlow(db, raced.flow_id) : null;
    return {
      outcome: "active_flow_exists",
      active_flow_run_id: raced?.id,
      active_flow_id: raced?.flow_id,
      active_flow_name: racedFlow?.name,
    };
  }
  if (result.kind === "insert_error") {
    return { outcome: "error", message: result.message };
  }

  // P1 bug #2 — `createAndStartFlowRun` already ran the run's first
  // advance (inside `result`'s creation) and, on any terminal failure,
  // already persisted `status='failed'` via `endRun()`. That is the
  // authoritative truth this function is missing entirely below if we
  // don't check it: `result.kind === "started"` only means "a row was
  // inserted", not "it's still going" or "it went well".
  //
  // Deliberately a SEPARATE read here, scoped to `startFlowManually`
  // only — `createAndStartFlowRun` itself, `startNewRun`, and
  // `dispatchInboundToFlows` (the automatic-trigger path) are
  // untouched and pay no extra query for this. The manual-start route
  // is the only caller that turns this into a synchronous HTTP
  // response a human is watching, so it's the only one that needs to
  // know.
  const { data: finalRunData, error: finalRunErr } = await db
    .from("flow_runs")
    .select("status, end_reason")
    .eq("id", result.run.id)
    .eq("account_id", accountId)
    .maybeSingle();
  if (finalRunErr) {
    console.error("[flows] startFlowManually final-status lookup error:", finalRunErr.message);
    return { outcome: "error", message: finalRunErr.message };
  }
  // Fail closed: `maybeSingle()` can also resolve with `data: null` and
  // `error: null` (zero rows matched) — a row we just inserted (and can
  // see via `result.run`) failing to be found by its own id here would
  // be an inconsistency worth surfacing loudly, NEVER a silent "so it
  // must not be failed, report started". This should not happen in
  // practice (service-role client, no delete path for flow_runs), but
  // this function decides whether a human sees a false success — it
  // must never assume "not failed" from an absence of data.
  if (!finalRunData) {
    console.error(
      "[flows] startFlowManually final-status lookup found no row for a run that was just created",
      { flow_run_id: result.run.id, account_id: accountId },
    );
    return { outcome: "error", message: "Flow run not found immediately after creation" };
  }
  const finalRun = finalRunData as { status: string; end_reason: string | null };
  if (finalRun.status === "failed") {
    // Logged server-side only — never returned to the caller (may
    // contain a raw exception message, a Meta API error, or other
    // internal detail; see advanceFromNodeKey's error branches).
    console.error("[flows] manual start failed immediately:", {
      flow_run_id: result.run.id,
      flow_id: flow.id,
      end_reason: finalRun.end_reason,
    });
    return {
      outcome: "run_failed_immediately",
      flow_run_id: result.run.id,
      flow_id: flow.id,
      flow_name: flow.name,
    };
  }

  // Any other status — completed (immediate `end` node), handed_off,
  // paused_by_agent (e.g. a contact-blocked race), or still active
  // (suspended waiting for a reply) — is a legitimate "started" result.
  return {
    outcome: "started",
    flow_run_id: result.run.id,
    flow_id: flow.id,
    flow_name: flow.name,
    ...(replacing ? { replaced_flow_run_id: replacing.id } : {}),
  };
}

// ============================================================
// Durable waits: resumption (called by /api/flows/waits/cron).
//
// Four distinct steps, each with its own failure behaviour (see qa/durable-wait/DESIGN.md):
//   1. CLAIM    claim_due_flow_waits: one worker gets the run (lease + token). A crash here leaves the wait intact: the
//               lease expires and another worker claims it. Nothing is lost, nothing is duplicated.
//   2. CONSUME  consume_flow_wait: the token holder ends the wait and moves the run to the next node in ONE statement.
//               From here on the wait can never be resumed again.
//   3. ADVANCE  advanceFromNodeKey: walks the following nodes in memory (the legacy engine only persists progress when
//               it suspends). A crash between 2 and the first send LOSES the follow-up (the run is stranded at the next
//               node until the stale-run sweep ends it); it can never duplicate it.
//   4. EFFECTS  each send is a Meta call followed by an event row. A crash after Meta accepted a message but before the
//               loop finished cannot be recovered without a duplicate, exactly as for any legacy multi-node advance.
// Execution therefore stays disabled per account until these windows are accepted (FLOW_DURABLE_WAIT_EXECUTION_ACCOUNT_IDS).
// ============================================================

export interface ResumeWaitsSummary {
  claimed: number;
  resumed: number;
  /** Claimed but not resumed because the run was cancelled / the flow is no longer usable (the run was ended or left alone). */
  skipped: number;
  /** Lost the race at consume time (another worker or a cancellation got there first). */
  lost: number;
  failed: number;
  /** True when the time budget ended the pass early; the rest is picked up by the next pass. */
  budgetExhausted: boolean;
}

export async function resumeDueFlowWaits(options: {
  accountIds: string[];
  limit?: number;
  leaseSeconds?: number;
  /** Stop starting new resumptions after this many milliseconds (default 45 000). */
  budgetMs?: number;
  db?: AdminClient;
}): Promise<ResumeWaitsSummary> {
  const db = options.db ?? supabaseAdmin();
  const summary: ResumeWaitsSummary = { claimed: 0, resumed: 0, skipped: 0, lost: 0, failed: 0, budgetExhausted: false };
  if (options.accountIds.length === 0) return summary;
  const started = Date.now();
  const { data, error } = await db.rpc("claim_due_flow_waits", {
    p_account_ids: options.accountIds,
    p_limit: options.limit ?? 25,
    p_lease_seconds: options.leaseSeconds ?? 300,
  });
  if (error) throw new Error(`claim_due_flow_waits failed: ${error.message}`);
  const claims = (data ?? []) as Array<{ run_id: string; account_id: string; flow_id: string; node_key: string; claim_token: string; due_at: string }>;
  summary.claimed = claims.length;
  for (const claim of claims) {
    if (Date.now() - started > (options.budgetMs ?? 45_000)) {
      // Unprocessed claims simply keep their lease; they are re-claimed after it expires (<= leaseSeconds).
      summary.budgetExhausted = true;
      break;
    }
    try {
      const outcome = await resumeOneWait(db, claim);
      summary[outcome] += 1;
    } catch (err) {
      summary.failed += 1;
      console.error("[flows] durable wait resume threw:", err instanceof Error ? err.message : err);
    }
  }
  return summary;
}

async function resumeOneWait(
  db: AdminClient,
  claim: { run_id: string; account_id: string; flow_id: string; node_key: string; claim_token: string; due_at: string },
): Promise<"resumed" | "skipped" | "lost" | "failed"> {
  const { data: runRow } = await db.from("flow_runs").select("*").eq("id", claim.run_id).eq("account_id", claim.account_id).maybeSingle();
  const run = runRow as FlowRunRow | null;
  // Cancelled (agent, block, sweep, deleted flow) or taken over by another worker since the claim: leave it alone.
  if (!run || run.status !== "active" || run.wait_claim_token !== claim.claim_token) return "lost";

  const flow = await loadFlow(db, run.flow_id);
  if (!flow || flow.status !== "active" || flow.account_id !== run.account_id) {
    // The flow was paused / archived / deleted while the customer waited: do not send on its behalf.
    await logEvent(db, run.id, "error", claim.node_key, { reason: "flow_not_active_at_resume" });
    await endRun(db, run.id, "failed", "flow_not_active_at_resume");
    return "skipped";
  }
  if (run.current_flow_id) {
    // Parked inside a called flow: every flow of the stack must still be the one the call pinned, or nothing continues.
    const { data: verdictData, error: verdictError } = await verifyRunStack(db, run);
    const verdict = verdictData as { ok?: boolean; reason?: string } | null;
    if (verdictError || !verdict?.ok) {
      await logEvent(db, run.id, "error", claim.node_key, { reason: "subflow_stack_invalid", code: verdictError ? "rpc_failed" : (verdict?.reason ?? "unknown") });
      await endRun(db, run.id, "failed", "subflow_stack_invalid");
      return "skipped";
    }
  }
  const nodes = await loadAllNodes(db, currentFlowIdOf(run));
  const waitNode = nodes.get(claim.node_key);
  const cfg = waitNode?.config as unknown as DelayNodeConfig | undefined;
  const next = cfg?.next_node_key;
  if (!waitNode || waitNode.node_type !== "delay" || !isDurableWaitConfig(cfg) || !next || !nodes.has(next)) {
    await logEvent(db, run.id, "error", claim.node_key, { reason: "wait_node_invalid_at_resume" });
    await endRun(db, run.id, "failed", "wait_node_invalid_at_resume");
    return "skipped";
  }

  const turn = run.contact_id ? await takeContactTurn(db, run.account_id, run.contact_id, isContactBusy(run.account_id, run.contact_id)) : null;
  const state = (await laneState(db, run.account_id)).state;
  if (state === "unknown" || (turn && (turn.busy || (!turn.proven && state !== "off")))) {
    // Somebody else is walking this contact, or what this account does cannot be read: give the claim back so the next pass retries, instead of waiting for it to expire.
    await turn?.release();
    await db.from("flow_runs").update({ wait_claim_token: null, wait_claimed_at: null }).eq("id", run.id).eq("account_id", run.account_id).eq("wait_claim_token", claim.claim_token);
    return "lost";
  }
  try {
    const lanes = run.conversation_id ? await followUpConfig(db, run.account_id) : null;
    // The customer goes first: a message still waiting for its turn is handled before any timer of this contact.
    if (lanes && ((await hasQueuedMessages(db, run.account_id, run.contact_id!)) || (laneOf(run) !== "main" && (await hasFreshCustomerMessage(db, run.conversation_id!))))) {
      await db.from("flow_runs").update({ wait_claim_token: null, wait_claimed_at: null }).eq("id", run.id).eq("account_id", run.account_id).eq("wait_claim_token", claim.claim_token);
      return "lost";
    }
    return await consumeAndAdvance(db, run, claim, next, nodes);
  } finally {
    await turn?.release();
    if (run.contact_id && laneOf(run) !== "main") await drainQueuedMessages(db, run.account_id, run.contact_id);
  }
}

async function consumeAndAdvance(
  db: AdminClient,
  run: FlowRunRow,
  claim: { claim_token: string; node_key: string; due_at: string },
  next: string,
  nodes: Map<string, FlowNodeRow>,
): Promise<"resumed" | "lost" | "failed"> {
  // CONSUME: from this point the wait cannot be resumed again by anyone.
  const { data: consumed, error: consumeError } = await db.rpc("consume_flow_wait", {
    p_account_id: run.account_id,
    p_run_id: run.id,
    p_claim_token: claim.claim_token,
    p_next_node_key: next,
  });
  if (consumeError) throw new Error(`consume_flow_wait failed: ${consumeError.message}`);
  if (consumed !== true) return "lost";

  await logEvent(db, run.id, "node_entered", claim.node_key, {
    node_type: "delay",
    reason: "wait_resumed",
    due_at: claim.due_at,
    late_ms: Math.max(0, Date.now() - new Date(claim.due_at).getTime()),
  });
  const advancing: FlowRunRow = { ...run, current_node_key: next, wait_until: null, wait_node_key: null, wait_claim_token: null, wait_claimed_at: null };
  try {
    await advanceFromNodeKey(db, advancing, next, nodes);
  } catch (err) {
    await logEvent(db, run.id, "error", next, { reason: "resume_advance_failed", detail: err instanceof Error ? err.message : String(err) });
    await endRun(db, run.id, "failed", "resume_advance_failed");
    return "failed";
  }
  return "resumed";
}

// ============================================================
// Recovery of stranded runs (P8). Conservative on purpose: what the engine has in memory when a process dies is lost, so a
// stranded run is only RESUMED when the event log proves that nothing was sent after the last persisted cursor. Any send whose
// outcome is unknown is NEVER repeated: the run is ended and the incident is on record.
// ============================================================

/** Recovery never touches a run whose last progress is older than this: it is reported for human review instead (D1). */
export const RECOVERY_MAX_AGE_SECONDS = 30 * 60;
/** Upper bound of runs read per window and pass; a window that hits it is reported as truncated. */
const RECOVERY_SCAN_LIMIT = 500;
/** Review list cap (the list is part of the cron response). */
const RECOVERY_REVIEW_CAP = 50;

export type RecoveryMode = "dry-run" | "active";
/** Recovery only acts when FLOW_RECOVERY_ACTIVE=true. Anything else (including unset) is dry-run: select, assess and report, change nothing. */
export function recoveryModeFromEnv(): RecoveryMode {
  return process.env.FLOW_RECOVERY_ACTIVE === "true" ? "active" : "dry-run";
}

export type RecoveryReviewReason =
  | "too_old"            // older than RECOVERY_MAX_AGE_SECONDS: never automatic, a person decides
  | "not_safe"           // within the max age but the evidence says resuming is not safe (unconfirmed send, send after the cursor)
  | "node_missing"       // the node the cursor points to does not exist any more
  | "evidence_error";    // the evidence could not be read: nothing is assumed

export interface RecoveryReviewItem {
  run_id: string;
  account_id: string;
  node_key: string | null;
  age_s: number;
  reason: RecoveryReviewReason;
  /** What the event log + outbound messages say about resuming it: only "recoverable" would be safe. */
  evidence?: "recoverable" | "ambiguous" | "unsafe" | "outbound_since_cursor";
}

export interface RecoverySummary {
  examined: number; resumed: number; ambiguous: number; unsafe: number; skipped: number; failed: number;
  mode?: RecoveryMode;
  /** Active runs without a wait, quiet for at least minAgeSeconds (both windows). */
  candidates?: number;
  /** Of those, runs that legitimately wait for the customer (buttons, lists, input) or for a durable timer: never stranded. */
  waiting?: number;
  /** Auto-advancing, within the max age: the ones recovery may act on. */
  eligible?: number;
  /** Auto-advancing but older than the max age: excluded from automatic recovery. */
  too_old?: number;
  /** Eligible runs whose evidence says resuming is safe (dry-run: what an active pass would resume). */
  would_resume?: number;
  truncated?: boolean;
  review?: RecoveryReviewItem[];
}

type EvidenceRow = {
  event_type: string;
  node_key: string | null;
  payload: Record<string, unknown>;
  created_at: string;
};

/** Pure decision, exported for tests. `events` are the run's events NEWER than its last persisted cursor, oldest first. */
export function classifyStrandedRun(events: EvidenceRow[]): { kind: "recoverable" } | { kind: "ambiguous"; nodeKey: string | null } | { kind: "unsafe" } {
  let pendingIntent: EvidenceRow | null = null;
  let sentAfterCursor = false;
  for (const e of events) {
    if (e.event_type === "node_entered" && e.payload?.reason === "send_intent") pendingIntent = e;
    else if (e.event_type === "message_sent") { sentAfterCursor = true; pendingIntent = null; }
  }
  if (pendingIntent) return { kind: "ambiguous", nodeKey: pendingIntent.node_key };   // an intent without its confirmation: the message may or may not have left
  if (sentAfterCursor) return { kind: "unsafe" };                                    // the run progressed in memory after the cursor and sent something: cannot replay safely
  return { kind: "recoverable" };
}

/** Does the conversation hold bot messages after the run's cursor that no message_sent event accounts for? Then a send happened that the log does not confirm. */
async function hasUnconfirmedOutbound(db: AdminClient, run: FlowRunRow, events: EvidenceRow[]): Promise<boolean> {
  if (!run.conversation_id) return false;
  const { count, error } = await db
    .from("messages").select("id", { count: "exact", head: true }).eq("conversation_id", run.conversation_id).eq("sender_type", "bot").gte("created_at", run.last_advanced_at);
  if (error) throw new Error("recovery_outbound_lookup_failed");
  return (count ?? 0) > events.filter((e) => e.event_type === "message_sent").length;
}

type StrandedAssessment = { kind: "recoverable" } | { kind: "ambiguous"; nodeKey: string | null } | { kind: "unsafe" } | { kind: "outbound_since_cursor" };

/** Evidence for one run: the event log after the cursor, then the conversation's outbound messages. Read-only. */
async function assessStrandedRun(db: AdminClient, run: FlowRunRow): Promise<StrandedAssessment> {
  const { data: events, error } = await db
    .from("flow_run_events").select("event_type, node_key, payload, created_at").eq("flow_run_id", run.id).gt("created_at", run.last_advanced_at).order("created_at", { ascending: true }).order("id", { ascending: true });
  if (error) throw new Error("recovery_evidence_lookup_failed");
  const rows = (events ?? []) as EvidenceRow[];
  const verdict = classifyStrandedRun(rows);
  if (verdict.kind !== "recoverable") return verdict;
  if (await hasUnconfirmedOutbound(db, run, rows)) return { kind: "outbound_since_cursor" };
  return verdict;
}

/**
 * Stranded-run recovery (D1). Selection no longer starves: instead of "the 25 oldest quiet runs" (which, with many runs legitimately
 * waiting for a button tap, were always the same 25 and hid everything after them), the quiet runs are read in two bounded windows
 * (within / beyond the max age), the node type of each is resolved, and only auto-advancing runs are considered.
 *   - within the max age AND safe evidence -> eligible (dry-run reports it; active mode resumes it)
 *   - beyond the max age -> NEVER automatic and its state is NOT changed: it is listed in `review` for a person
 *   - waiting for the customer / a durable timer -> counted, never touched
 * In dry-run nothing is written: no cursor take-over, no event, no state change, no send.
 */
export async function recoverStrandedRuns(options: { accountIds: string[]; minAgeSeconds?: number; maxAgeSeconds?: number; limit?: number; mode?: RecoveryMode; db?: AdminClient }): Promise<RecoverySummary> {
  const db = options.db ?? supabaseAdmin();
  const mode = options.mode ?? recoveryModeFromEnv();
  const summary: RecoverySummary = { examined: 0, resumed: 0, ambiguous: 0, unsafe: 0, skipped: 0, failed: 0, mode, candidates: 0, waiting: 0, eligible: 0, too_old: 0, would_resume: 0, truncated: false, review: [] };
  if (options.accountIds.length === 0) return summary;
  // D1 safety boundary is absolute, even for callers passing explicit overrides.
  // Older runs are for manual review, never automatic recovery.
  const minAge = Math.min(Math.max(options.minAgeSeconds ?? 300, 0), RECOVERY_MAX_AGE_SECONDS);
  const maxAge = Math.min(Math.max(options.maxAgeSeconds ?? RECOVERY_MAX_AGE_SECONDS, minAge), RECOVERY_MAX_AGE_SECONDS);
  const now = Date.now();
  const quietBefore = new Date(now - minAge * 1000).toISOString();
  const tooOldBefore = new Date(now - maxAge * 1000).toISOString();
  const limit = options.limit ?? 25;

  const readWindow = async (window: "recent" | "old"): Promise<FlowRunRow[]> => {
    let q = db.from("flow_runs").select("*").eq("status", "active").is("wait_until", null).in("account_id", options.accountIds);
    q = window === "recent" ? q.gte("last_advanced_at", tooOldBefore).lt("last_advanced_at", quietBefore) : q.lt("last_advanced_at", tooOldBefore);
    const { data, error } = await q.order("last_advanced_at", { ascending: true }).limit(RECOVERY_SCAN_LIMIT);
    if (error) throw new Error(`stranded run lookup failed: ${error.message}`);
    const rows = (data ?? []) as FlowRunRow[];
    if (rows.length >= RECOVERY_SCAN_LIMIT) summary.truncated = true;
    return rows;
  };
  const recent = await readWindow("recent");
  const old = await readWindow("old");
  summary.candidates = recent.length + old.length;

  const nodeCache = new Map<string, Map<string, FlowNodeRow>>();
  const nodesOf = async (flowId: string) => {
    let nodes = nodeCache.get(flowId);
    if (!nodes) { nodes = await loadAllNodes(db, flowId); nodeCache.set(flowId, nodes); }
    return nodes;
  };
  const review = (run: FlowRunRow, reason: RecoveryReviewReason, evidence?: RecoveryReviewItem["evidence"]) => {
    if (summary.review!.length < RECOVERY_REVIEW_CAP) {
      summary.review!.push({ run_id: run.id, account_id: run.account_id, node_key: run.current_node_key ?? null, age_s: Math.round((now - new Date(run.last_advanced_at).getTime()) / 1000), reason, ...(evidence ? { evidence } : {}) });
    }
  };
  /** "auto" = the cursor sits on a node the engine advances by itself, so a quiet run there is stranded; "waiting" = legitimately parked. */
  const nature = async (run: FlowRunRow): Promise<"auto" | "waiting" | "missing"> => {
    if (!run.current_node_key) return "missing";
    const node = (await nodesOf(currentFlowIdOf(run))).get(run.current_node_key);
    if (!node) return "missing";
    if (!isAutoAdvancing(node.node_type) || (node.node_type === "delay" && isDurableWaitConfig(node.config))) return "waiting";
    return "auto";
  };

  for (const run of old) {
    try {
      const kind = await nature(run);
      if (kind === "waiting") { summary.waiting! += 1; continue; }
      if (kind === "missing") { summary.skipped += 1; review(run, "node_missing"); continue; }
      summary.too_old! += 1;
      let evidence: RecoveryReviewItem["evidence"] | undefined;
      try { evidence = (await assessStrandedRun(db, run)).kind; } catch { /* the item is still reported, without evidence */ }
      review(run, "too_old", evidence);
    } catch (err) {
      summary.failed += 1;
      console.error("[flows] stranded run review failed:", err instanceof Error ? err.message : err);
    }
  }

  let acted = 0;
  for (const run of recent) {
    if (acted >= limit) break;
    try {
      const kind = await nature(run);
      if (kind === "waiting") { summary.waiting! += 1; continue; }
      if (kind === "missing") { summary.skipped += 1; review(run, "node_missing"); continue; }
      summary.eligible! += 1;
      if (mode === "dry-run") {
        let verdict: StrandedAssessment;
        try { verdict = await assessStrandedRun(db, run); } catch { review(run, "evidence_error"); summary.failed += 1; continue; }
        if (verdict.kind === "recoverable") summary.would_resume! += 1;
        else if (verdict.kind === "ambiguous") summary.ambiguous += 1;
        else summary.unsafe += 1;
        if (verdict.kind !== "recoverable") review(run, "not_safe", verdict.kind);
        summary.examined += 1;
        acted += 1;
        continue;
      }
      // A pass of this process is still walking the contact: the cursor only looks old because it is persisted on suspension.
      const turn = run.contact_id ? await takeContactTurn(db, run.account_id, run.contact_id, isContactBusy(run.account_id, run.contact_id)) : null;
      let outcome: Awaited<ReturnType<typeof recoverOneStrandedRun>>;
      try {
        const state = (await laneState(db, run.account_id)).state;
        if (state === "unknown" || (turn && (turn.busy || (!turn.proven && state !== "off")))) { summary.skipped += 1; continue; }
        outcome = await recoverOneStrandedRun(db, run);
      } finally {
        await turn?.release();
      }
      summary.examined += outcome === "skipped" ? 0 : 1;
      summary[outcome] += 1;
      acted += 1;
    } catch (err) {
      summary.failed += 1;
      console.error("[flows] stranded run recovery threw:", err instanceof Error ? err.message : err);
    }
  }
  return summary;
}

async function recoverOneStrandedRun(db: AdminClient, run: FlowRunRow): Promise<"resumed" | "ambiguous" | "unsafe" | "skipped" | "failed"> {
  if (!run.current_node_key) return "skipped";
  const flowId = currentFlowIdOf(run);
  const nodes = await loadAllNodes(db, flowId);
  const node = nodes.get(run.current_node_key);
  // Runs that legitimately wait for the customer (buttons, lists, collect_input) are not stranded, however long they have been quiet.
  if (!node || !isAutoAdvancing(node.node_type) || (node.node_type === "delay" && isDurableWaitConfig(node.config))) return "skipped";
  const verdict = await assessStrandedRun(db, run);
  if (verdict.kind === "ambiguous") {
    await logEvent(db, run.id, "error", verdict.nodeKey, { reason: "send_outcome_unknown", detail: "intent recorded, no confirmation; NOT resent" });
    await endRun(db, run.id, "failed", "send_outcome_unknown");
    return "ambiguous";
  }
  if (verdict.kind === "unsafe" || verdict.kind === "outbound_since_cursor") {
    await logEvent(db, run.id, "error", run.current_node_key, { reason: "recovery_not_safe", detail: "progress after the last cursor included a send; not replayed" });
    await endRun(db, run.id, "failed", "recovery_not_safe");
    return "unsafe";
  }
  // Take the run: only one recovery worker can move the cursor timestamp it just read.
  const { data: taken, error: takeError } = await db
    .from("flow_runs").update({ last_advanced_at: new Date().toISOString() }).eq("id", run.id).eq("account_id", run.account_id).eq("status", "active").eq("last_advanced_at", run.last_advanced_at).is("wait_until", null).select("id");
  if (takeError || !taken || taken.length === 0) return "skipped";
  const flow = await loadFlow(db, run.flow_id);
  if (!flow || flow.status !== "active" || flow.account_id !== run.account_id) {
    await logEvent(db, run.id, "error", run.current_node_key, { reason: "flow_not_active_at_recovery" });
    await endRun(db, run.id, "failed", "flow_not_active_at_recovery");
    return "failed";
  }
  if (run.current_flow_id) {
    const { data: verdictData, error: verdictError } = await verifyRunStack(db, run);
    const stack = verdictData as { ok?: boolean; reason?: string } | null;
    if (verdictError || !stack?.ok) {
      await logEvent(db, run.id, "error", run.current_node_key, { reason: "subflow_stack_invalid", code: verdictError ? "rpc_failed" : (stack?.reason ?? "unknown") });
      await endRun(db, run.id, "failed", "subflow_stack_invalid");
      return "failed";
    }
  }
  await logEvent(db, run.id, "node_entered", run.current_node_key, { reason: "stranded_run_resumed" });
  try {
    await advanceFromNodeKey(db, run, run.current_node_key, nodes);
  } catch (err) {
    await logEvent(db, run.id, "error", run.current_node_key, { reason: "recovery_advance_failed", detail: err instanceof Error ? err.message : String(err) });
    await endRun(db, run.id, "failed", "recovery_advance_failed");
    return "failed";
  }
  return "resumed";
}
