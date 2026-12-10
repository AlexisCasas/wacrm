/**
 * FLOW-01 — a button / list tap that arrives after the run that asked the question was closed by the 24 h stale sweep.
 *
 * The sweep stays as it is. This module only decides whether the tap can still be honoured: it finds the expired run that sent the
 * tapped message, checks every reason NOT to answer, and claims the run so it can be recovered exactly once. The engine starts the
 * new run; nothing here sends a message.
 *
 * Off unless FLOW_LATE_REPLY_SCOPE=all, or the account id is listed in FLOW_LATE_REPLY_ACCOUNT_IDS (see flow-scope.ts).
 */
import type { SupabaseClient } from "@supabase/supabase-js";
import { listedAccountIds, readScope } from "./flow-scope";
import { INHERITED_REFERENCE_KEY, REPLY_GUARD_VARS_KEY } from "./customer-reply-condition";
import { keywordAutomationsPausedFailClosed } from "@/lib/contacts/automation-pause";
import { isExecutionStoppedByOrder } from "@/lib/contacts/blocking";
import type { FlowNodeRow, FlowRow, FlowRunRow, SendButtonsNodeConfig, SendListNodeConfig } from "./types";

export const LATE_REPLY_SCOPE_ENV = "FLOW_LATE_REPLY_SCOPE";
export const LATE_REPLY_ACCOUNT_IDS_ENV = "FLOW_LATE_REPLY_ACCOUNT_IDS";

export const EXPIRED_END_REASON = "stale_sweep";
export const RECOVERED_END_REASON = "stale_sweep_recovered";

/**
 * A newer run closed as `paused_by_agent` is a person's takeover ONLY when it says so (`agent_replied`, `order_confirmed`...). The two
 * reasons below mean the SYSTEM parked it because the customer (or an operator) started another flow: not a human conversation, so
 * they must not make an older menu's tap unanswerable. In production the keyword one alone is ~8 000 runs a month.
 */
const SYSTEM_REPLACED_END_REASONS: ReadonlySet<string> = new Set(["replaced_by_keyword_flow", "replaced_by_manual_flow"]);

/** Meta only accepts free-form messages within 24 h of the customer's last message; the margin covers a long branch. */
const SERVICE_WINDOW_MS = 23 * 60 * 60 * 1000;

export function isLateReplyRecoveryEnabled(accountId: string): boolean {
  if (typeof accountId !== "string" || accountId.length === 0) return false;
  const scope = readScope(LATE_REPLY_SCOPE_ENV);
  if (scope === "off") return false;
  if (scope === "all") return true;
  return listedAccountIds(LATE_REPLY_ACCOUNT_IDS_ENV).includes(accountId.toLowerCase());
}

/**
 * Evidence of the flow version that asked a question, stored with the send. Empty when the feature is off or the hash cannot be read:
 * the recovery then falls back to the node timestamps.
 */
export async function promptVersionEvidence(db: SupabaseClient, accountId: string, flowId: string): Promise<{ graph_hash?: string }> {
  if (!isLateReplyRecoveryEnabled(accountId)) return {};
  try {
    const { data, error } = await db.rpc("flow_graph_hash", { p_flow_id: flowId });
    return !error && typeof data === "string" ? { graph_hash: data } : {};
  } catch {
    return {};
  }
}

export type LateReplyRejection =
  | "run_not_expired"
  | "prompt_already_answered"
  | "superseded_by_newer_run"
  | "service_window_closed"
  | "contact_blocked"
  | "automations_paused"
  | "order_confirmed"
  | "agent_intervened"
  | "flow_not_active"
  | "flow_version_changed"
  | "needs_parent_context"
  | "option_not_found"
  | "claim_lost"
  | "check_failed";

export type LateReplyPlan = {
  expired: FlowRunRow;
  flow: FlowRow;
  nodes: Map<string, FlowNodeRow>;
  promptNodeKey: string;
  nextNodeKey: string;
  vars: Record<string, unknown>;
};

export type LateReplyDecision =
  | { kind: "not_applicable" }
  /** The very tap that was already recovered, delivered again. */
  | { kind: "duplicate" }
  | { kind: "rejected"; code: LateReplyRejection; runId: string; nodeKey: string }
  | { kind: "recover"; plan: LateReplyPlan };

export type LateReplyInput = {
  accountId: string;
  contactId: string;
  conversationId: string;
  replyId: string;
  metaMessageId: string;
  /** The wamid of the message the customer tapped (`context.id`). */
  contextMessageId: string;
};

/** A read that fails must never be read as "nothing there": every query goes through this. */
async function must<T>(query: PromiseLike<{ data: unknown; error: { message?: string } | null }>): Promise<T> {
  const { data, error } = await query;
  if (error) throw new Error(error.message ?? "query_failed");
  return data as T;
}

function nextNodeFor(node: FlowNodeRow, replyId: string): string | null {
  if (node.node_type === "send_buttons") {
    return (node.config as unknown as SendButtonsNodeConfig).buttons?.find((b) => b.reply_id === replyId)?.next_node_key || null;
  }
  if (node.node_type === "send_list") {
    for (const section of (node.config as unknown as SendListNodeConfig).sections ?? []) {
      const row = section.rows?.find((r) => r.reply_id === replyId);
      if (row) return row.next_node_key || null;
    }
  }
  return null;
}

async function loadNodes(db: SupabaseClient, flowId: string): Promise<FlowNodeRow[]> {
  return (await must<FlowNodeRow[] | null>(db.from("flow_nodes").select("*").eq("flow_id", flowId))) ?? [];
}

const savedAfter = (nodes: FlowNodeRow[], iso: string) =>
  nodes.some((n) => Date.parse((n as FlowNodeRow & { created_at: string }).created_at) > Date.parse(iso));

/**
 * Saving a flow deletes and re-inserts its nodes, so a node newer than the question means the flow was edited afterwards. Flows this
 * one can call are held to the same rule (they would otherwise run content that did not exist when the question was asked).
 */
async function calledFlowsUnchanged(db: SupabaseClient, accountId: string, nodes: FlowNodeRow[], askedAt: string, seen: Set<string>): Promise<boolean> {
  for (const node of nodes) {
    if (node.node_type !== "execute_flow") continue;
    const target = (node.config as { target_flow_id?: string }).target_flow_id;
    if (!target || seen.has(target)) continue;
    seen.add(target);
    const flow = await must<{ id: string } | null>(db.from("flows").select("id").eq("id", target).eq("account_id", accountId).eq("status", "active").maybeSingle());
    if (!flow) return false;
    const called = await loadNodes(db, target);
    if (savedAfter(called, askedAt) || !(await calledFlowsUnchanged(db, accountId, called, askedAt, seen))) return false;
  }
  return true;
}

export async function assessLateReply(db: SupabaseClient, input: LateReplyInput, now = new Date()): Promise<LateReplyDecision> {
  // 1. The tapped message must be one of OUR bot messages in this conversation.
  const prompt = await must<{ id: string; created_at: string } | null>(
    db.from("messages").select("id, created_at").eq("conversation_id", input.conversationId).eq("message_id", input.contextMessageId).eq("sender_type", "bot").maybeSingle(),
  );
  if (!prompt) return { kind: "not_applicable" };

  // 2. Which of this contact's runs (this account only) sent it?
  const runs = (await must<FlowRunRow[] | null>(
    db.from("flow_runs").select("*").eq("account_id", input.accountId).eq("contact_id", input.contactId).order("started_at", { ascending: false }),
  )) ?? [];
  if (runs.length === 0) return { kind: "not_applicable" };
  const sends = (await must<Array<{ flow_run_id: string; node_key: string | null; payload: Record<string, unknown> }> | null>(
    db.from("flow_run_events").select("flow_run_id, node_key, payload").in("flow_run_id", runs.map((r) => r.id)).eq("event_type", "message_sent")
      .filter("payload->>whatsapp_message_id", "eq", input.contextMessageId).limit(1),
  )) ?? [];
  const send = sends[0];
  const run = send && runs.find((r) => r.id === send.flow_run_id);
  if (!send?.node_key || !run) return { kind: "not_applicable" };
  const promptNodeKey = send.node_key;
  const reject = (code: LateReplyRejection): LateReplyDecision => ({ kind: "rejected", code, runId: run.id, nodeKey: promptNodeKey });

  // 3. Only a run the 24 h sweep closed while it was still waiting on THIS question. Operator, security and failure endings stay closed.
  if (run.status === "timed_out" && run.end_reason === RECOVERED_END_REASON) {
    const same = (await must<Array<{ id: number | string }> | null>(
      db.from("flow_run_events").select("id").eq("flow_run_id", run.id).eq("event_type", "reply_received")
        .filter("payload->>meta_message_id", "eq", input.metaMessageId).limit(1),
    )) ?? [];
    return same.length > 0 ? { kind: "duplicate" } : reject("prompt_already_answered");
  }
  if (run.status !== "timed_out" || run.end_reason !== EXPIRED_END_REASON) return reject("run_not_expired");
  if (run.current_node_key !== promptNodeKey) return reject("prompt_already_answered");

  // 4. Meta's customer service window: opened by this very tap, unless the webhook is being processed far too late.
  const inbound = await must<{ created_at: string } | null>(
    db.from("messages").select("created_at").eq("conversation_id", input.conversationId).eq("message_id", input.metaMessageId).eq("sender_type", "customer").maybeSingle(),
  );
  if (!inbound || now.getTime() - Date.parse(inbound.created_at) > SERVICE_WINDOW_MS) return reject("service_window_closed");

  // 5. Restrictions on the contact.
  const contact = await must<{ blocked: boolean | null } | null>(
    db.from("contacts").select("blocked").eq("id", input.contactId).eq("account_id", input.accountId).maybeSingle(),
  );
  if (!contact || contact.blocked) return reject("contact_blocked");
  if (await isExecutionStoppedByOrder(db, input.accountId, input.contactId, { flowRunId: run.id })) return reject("order_confirmed");
  if (await keywordAutomationsPausedFailClosed(db, input.accountId, input.contactId)) return reject("automations_paused");
  const agentMessages = (await must<Array<{ id: string }> | null>(
    db.from("messages").select("id").eq("conversation_id", input.conversationId).eq("sender_type", "agent").gt("created_at", prompt.created_at).limit(1),
  )) ?? [];
  if (agentMessages.length > 0) return reject("agent_intervened");

  // 6. What happened to the contact since: a later run that a person took over, or that already got past this same question, wins.
  const flowId = run.current_flow_id ?? run.flow_id;
  const newer = runs.filter((r) => r.id !== run.id && Date.parse(r.started_at) > Date.parse(run.started_at));
  if (newer.some((r) => r.status === "handed_off" || (r.status === "paused_by_agent" && !SYSTEM_REPLACED_END_REASONS.has(r.end_reason ?? "")))) return reject("agent_intervened");
  const sameQuestion = newer.filter((r) => r.flow_id === flowId || r.flow_id === run.flow_id || r.current_flow_id === flowId);
  if (sameQuestion.length > 0) {
    const answered = (await must<Array<{ payload: { reply_id?: string | null } }> | null>(
      db.from("flow_run_events").select("payload").in("flow_run_id", sameQuestion.map((r) => r.id)).eq("event_type", "reply_received").eq("node_key", promptNodeKey),
    )) ?? [];
    if (answered.some((e) => e.payload.reply_id)) return reject("superseded_by_newer_run");
  }

  // 7. The flow must still exist, be active, and be the version that asked.
  const flows = (await must<FlowRow[] | null>(
    db.from("flows").select("*").in("id", [...new Set([run.flow_id, flowId])]).eq("account_id", input.accountId),
  )) ?? [];
  const flow = flows.find((f) => f.id === flowId);
  if (!flow || flows.some((f) => f.status !== "active") || !flows.some((f) => f.id === run.flow_id)) return reject("flow_not_active");
  const list = await loadNodes(db, flowId);
  const askedHash = typeof send.payload.graph_hash === "string" ? send.payload.graph_hash : null;
  if (askedHash) {
    if ((await must<string | null>(db.rpc("flow_graph_hash", { p_flow_id: flowId }))) !== askedHash) return reject("flow_version_changed");
  } else if (list.length === 0 || savedAfter(list, prompt.created_at)) {
    return reject("flow_version_changed");
  }
  if (!(await calledFlowsUnchanged(db, input.accountId, list, prompt.created_at, new Set([flowId])))) return reject("flow_version_changed");
  // A called flow is recovered on its own: a condition that reads the caller's context cannot be evaluated any more.
  if (run.current_flow_id && list.some((n) => JSON.stringify(n.config).includes(`"${INHERITED_REFERENCE_KEY}"`))) return reject("needs_parent_context");

  // 8. The option, by its id.
  const nodes = new Map(list.map((n) => [n.node_key, n]));
  const asked = nodes.get(promptNodeKey);
  const nextNodeKey = asked ? nextNodeFor(asked, input.replyId) : null;
  if (!nextNodeKey || !nodes.has(nextNodeKey)) return reject("option_not_found");

  const vars = { ...(run.vars ?? {}) };
  delete vars[REPLY_GUARD_VARS_KEY];
  return { kind: "recover", plan: { expired: run, flow, nodes, promptNodeKey, nextNodeKey, vars } };
}

/** One atomic conditional update: of any number of concurrent taps or repeated webhooks, exactly one gets `true`. */
export async function claimExpiredRun(db: SupabaseClient, accountId: string, runId: string): Promise<boolean> {
  const claimed = await must<Array<{ id: string }> | null>(
    db.from("flow_runs").update({ end_reason: RECOVERED_END_REASON })
      .eq("id", runId).eq("account_id", accountId).eq("status", "timed_out").eq("end_reason", EXPIRED_END_REASON).select("id"),
  );
  return (claimed?.length ?? 0) > 0;
}

/** Only when no new run could be created, so nothing was sent and a later tap may try again. */
export async function releaseExpiredRun(db: SupabaseClient, accountId: string, runId: string): Promise<void> {
  const { error } = await db.from("flow_runs").update({ end_reason: EXPIRED_END_REASON })
    .eq("id", runId).eq("account_id", accountId).eq("end_reason", RECOVERED_END_REASON);
  if (error) console.error("[flows] late reply release failed:", error.message);
}
