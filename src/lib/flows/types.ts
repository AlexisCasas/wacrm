/**
 * Type definitions for the Flows runtime.
 *
 * These mirror the Supabase schema added in migration 010 (`flows`,
 * `flow_nodes`, `flow_runs`, `flow_run_events`) plus the discriminated
 * unions the engine uses to typecheck node configs.
 *
 * Schema invariants enforced here that the DB CHECK constraints don't:
 *   - Each node_type maps to one config shape — adding a new node_type
 *     requires adding the matching config interface AND extending
 *     `FlowNodeConfig` so the engine's exhaustiveness checks light up.
 *   - Edges live INSIDE the config (each button row / list row carries
 *     `next_node_key`). The DB schema doesn't model this — the
 *     validator (PR #3) catches missing or orphan edges at save time.
 *
 * `next_node_key` is the stable string id stored in `flow_nodes.node_key`,
 * not a UUID, so flows can be cloned / templated without rewriting
 * references in JSONB.
 */

// ============================================================
// Node configs (discriminated union by node_type)
// ============================================================

export interface StartNodeConfig {
  /** Stable node_key of the first real node to advance to. */
  next_node_key: string;
}

export interface SendMessageNodeConfig {
  /** Plain text sent to the customer; can interpolate {{vars.X}}. */
  text: string;
  /** Explicit opt-in for a temporary Commercial badge after a successful payment-method send. */
  mark_payment_pending_24h?: boolean;
  /** Auto-advance target after the message lands at Meta. */
  next_node_key: string;
}

export interface SendButtonsNodeConfig {
  text: string;
  /** Optional header / footer lines around the buttons. */
  header_text?: string;
  footer_text?: string;
  /** 1-3 buttons; Meta cap enforced in meta-api validation. */
  buttons: Array<{
    /** Stable id sent back by Meta when this button is tapped. */
    reply_id: string;
    /** Visible label (≤ 20 chars per Meta). */
    title: string;
    /** node_key the runner advances to when this button is tapped. */
    next_node_key: string;
  }>;
}

export interface SendListNodeConfig {
  text: string;
  /** Label of the tap-to-expand button on the message bubble. */
  button_label: string;
  header_text?: string;
  footer_text?: string;
  /** 1-10 rows TOTAL across sections; cap enforced in meta-api. */
  sections: Array<{
    title?: string;
    rows: Array<{
      reply_id: string;
      title: string;
      description?: string;
      next_node_key: string;
    }>;
  }>;
}

/**
 * Sends a single image / video / document via WhatsApp, then
 * auto-advances. The media file is uploaded to the `flow-media`
 * Supabase Storage bucket by the builder; `media_url` is the public
 * URL Meta fetches at send time.
 *
 * Why one node with a `media_type` discriminator (rather than three
 * separate node types): Meta's send-side payload differs only in the
 * top-level key (`image` / `video` / `document`) and the
 * filename-on-document quirk. Modeling three node types would triple
 * the builder forms, engine cases, and add-menu entries for no
 * meaningful behavioural difference.
 */
export interface SendMediaNodeConfig {
  /**
   * `audio` is ALWAYS sent as a native WhatsApp voice note (OGG/Opus, mono):
   * `media_url` must be a verified voice note of the flow's account and
   * `media_sha256` its content hash, both produced by POST
   * /api/flows/voice-notes. Caption, filename and the ManyChat bridge field
   * do not apply to audio.
   */
  media_type: "image" | "video" | "document" | "audio";
  /** Public URL Meta will fetch. Uploaded via the builder's file picker. */
  media_url: string;
  /** Audio only: SHA-256 (hex) of the verified file; must match the hash in `media_url`. */
  media_sha256?: string;
  /** Optional caption shown under the media (Meta caps at 1024 chars). */
  caption?: string;
  /**
   * Filename shown in the recipient's chat. Documents only — Meta
   * ignores it for image/video. Defaults to the file's original name
   * at upload time; the user can edit it.
   */
  filename?: string;
  /**
   * TEMPORARY ManyChat coexistence bridge (PENDIENTE 02.1B — see
   * `engineSendMedia` in src/lib/flows/meta-send.ts). ManyChat's Public
   * API has no documented WhatsApp media send, so while the account's
   * outbound transport resolves to ManyChat, this node instead
   * triggers a manually-authored ManyChat Automation Flow — identified
   * by this `flow_ns` — that contains only the asset to relay.
   *
   * Ignored entirely once the account cuts over to Meta transport:
   * `media_url` above is sent directly and is the ONLY thing that
   * matters post-cutover, which is why it stays required regardless of
   * whether this field is set — it's the canonical, permanent asset
   * reference; this field is a temporary routing detail.
   *
   * Optional — a Flow authored for direct Meta sending has no reason
   * to carry one, and must not be blocked from saving/activating for
   * lacking it (see validate.ts).
   */
  manychat_bridge_flow_ns?: string;
  /** Auto-advance target after the send lands at Meta. */
  next_node_key: string;
}

export interface HandoffNodeConfig {
  /** Optional internal note written to flow_run_events.payload.note. */
  note?: string;
  /**
   * Optional agent user_id to assign on the conversation when this
   * node fires. Leave unset to flip the status without assignment.
   */
  assign_to?: string;
}

/**
 * Captures the customer's next free-text reply into
 * `flow_runs.vars[var_key]`, then advances.
 *
 * v1.5 ships without runtime validation (`validation` is accepted on
 * the config for forward compat but ignored by the runner); the
 * builder still surfaces the field so users can author flows that
 * v2 will start enforcing.
 */
export interface CollectInputNodeConfig {
  /** Prompt text sent to the customer before they reply. */
  prompt_text: string;
  /**
   * Key under which to store the captured text in
   * `flow_runs.vars`. Stable identifier — used by downstream
   * `condition` nodes and `handoff` notes via interpolation.
   */
  var_key: string;
  /**
   * Reserved for v2. Accepted on the config but ignored by the v1.5
   * runner — captures any non-empty text.
   */
  validation?: "any" | "email" | "phone" | "regex";
  /** Used only when `validation === 'regex'`. */
  regex?: string;
  /** Node to advance to after capture. */
  next_node_key: string;
}

export type ConditionOperator =
  | "equals"
  | "not_equals"
  | "contains"
  | "not_contains"
  | "starts_with"
  | "present"
  | "absent"
  /** Only with subject `customer_activity` (P7): the customer wrote after the reference send. */
  | "replied_after_reference";

export type ConditionSubject = "var" | "tag" | "contact_field" | "customer_activity";

/**
 * Routes the run based on a predicate over the contact's tags,
 * profile fields, or stored vars. Always auto-advances — no Meta
 * call, no customer-side input.
 */
/** One predicate over the contact or the run. The shape a legacy node keeps at its top level. */
export interface ConditionRule {
  subject: ConditionSubject;
  /**
   * For `var`: the key in flow_runs.vars.
   * For `tag`: the tag UUID (matched against contact_tags).
   * For `contact_field`: one of 'name' | 'email' | 'phone' | 'company', or `custom:<custom_field_id>`.
   * For `customer_activity`: the node_key of the send_message / send_media node whose first send is the reference.
   */
  subject_key: string;
  operator: ConditionOperator;
  /** Compared against `subject` for the value operators. Ignored for `present`/`absent`. */
  value?: string;
  /**
   * Text comparison only (`equals`, `not_equals`, `contains`, `not_contains`, `starts_with`).
   * Absent or `true` = case-sensitive (the behaviour every flow saved before this option had);
   * only an explicit `false` ignores upper/lower case.
   *
   * Unknown subjects: an absent or empty subject is "unknown", never "different". Every value
   * operator (negatives included) answers false for it; use `absent` to route unknown values.
   */
  case_sensitive?: boolean;
}

/**
 * Routes the run based on a predicate over the contact's tags,
 * profile fields, or stored vars. Always auto-advances — no Meta
 * call, no customer-side input.
 *
 * Legacy shape: one rule at the top level.
 */
export interface ConditionNodeConfig extends ConditionRule {
  /** Node to advance to when the predicate evaluates true. */
  true_next: string;
  /** Node to advance to when it evaluates false. */
  false_next: string;
}

/**
 * Compound shape (see condition-rules.ts): 1..10 rules joined by `match_mode`, the same two exits for all of them.
 * Never combined with the top-level rule keys of the legacy shape. `customer_activity` is not allowed inside.
 */
export interface CompoundConditionNodeConfig {
  match_mode: "all" | "any";
  conditions: ConditionRule[];
  true_next: string;
  false_next: string;
}

export interface SetTagNodeConfig {
  mode: "add" | "remove";
  /** Tag UUID. The builder picks from the user's existing tags. */
  tag_id: string;
  next_node_key: string;
}

/**
 * Short, in-process pause before auto-advancing. V1 scope only: a
 * bounded [1, 30] second `setTimeout`-style wait inside the SAME
 * advance-loop invocation — NOT a durable scheduler. There is no
 * persisted "waiting" checkpoint; if the process is recycled mid-delay,
 * the in-flight advance chain is lost, exactly like any other
 * auto-advancing node today (see engine.ts's module doc on
 * `advanceFromNodeKey`). The only durability requirement this node
 * DOES carry: the run's `status` is re-checked from the DB after the
 * sleep, before sending anything further — if an agent took over
 * (`status` flipped away from `'active'`, e.g. by
 * `send-message.ts`'s pause-on-agent-send) while the delay was
 * sleeping, the runner must NOT continue sending.
 */
export interface DelayNodeConfig {
  /** Whole seconds to wait. Clamped to [1, 30] at execution time — the
   *  builder also clamps on input so authored flows can't drift out of
   *  range. Absent on a durable wait. */
  seconds: number;
  next_node_key: string;
  /**
   * Durable wait (migration 069): when `unit` is present the node does NOT sleep in-process. The run is parked in
   * flow_runs.wait_* and the scheduler resumes it after `amount` x `unit` (1 second .. 30 days). See durable-wait.ts.
   */
  amount?: number;
  unit?: "seconds" | "minutes" | "hours" | "days";
}

/**
 * Sets one WA CRM custom field on the contact, then auto-advances.
 * Replicates ManyChat's "Set Custom User Field" action (e.g. the
 * Combo XTD automation's `Precio = 177` / `Producto = ...` steps).
 *
 * `field` uses the SAME `custom:<custom_field_id>` encoding Automations'
 * `update_contact_field` step already uses (see
 * src/lib/automations/engine.ts) — deliberately narrower than that
 * step for v1: only custom fields are writable here, not the built-in
 * name/email/company columns, since every ManyChat action this node
 * replaces targets a custom field. `value` supports `{{vars.X}}`
 * interpolation against `flow_runs.vars`, same syntax `send_message`
 * already uses.
 */
export interface SetContactFieldNodeConfig {
  /** `custom:<custom_field_id>` — any other shape is rejected at
   *  execution time (logged, not thrown — see engine.ts). */
  field: string;
  value: string;
  next_node_key: string;
}

/**
 * Sends the contact's product voice notes from the audio-guide catalog ("Audios por producto"). See src/lib/flows/product-audios.ts.
 * Every route is required so no outcome can fall off the graph; the gate is required so an unconfigured node can never send.
 */
export interface SendProductAudiosNodeConfig {
  /**
   * Whether a tag is required before sending: "required" (the contact must carry `gate_tag_id`) or "none" (no extra tag). A node saved before
   * this field existed has none and keeps meaning "required". See product-audios-config.ts.
   */
  gate_mode?: "required" | "none";
  /** The tag a contact must carry when `gate_mode` is "required" (empty when "none"). Provisional: not claimed to reproduce ManyChat's Switch. */
  gate_tag_id: string;
  /** "auto" (default, and the meaning of a node without it): read the contact's Producto field. "manual": use `product_id`. */
  product_source?: "auto" | "manual";
  /** product_source "manual": the catalog product (audio_guide_products.id) of the SAME account this node sends. */
  product_id?: string;
  /** product_source "auto": optional explicit custom field holding the product; otherwise the account's single field named "Producto". */
  product_field_id?: string;
  /**
   * Which audios of the product: "all" (default, and the meaning of a node without it) sends every active audio; "single" sends the ONE audio
   * classified with `purpose_id` + `identifier_id` (migration 076). See product-audios-config.ts.
   */
  audio_selection?: "all" | "single";
  /** audio_selection "single": the purpose (audio_guide_purposes.id) of the SAME account. */
  purpose_id?: string;
  /** audio_selection "single": the identifier (audio_guide_identifiers.id) of the SAME account. */
  identifier_id?: string;
  /** Every audio was sent. */
  next_node_key: string;
  /** No Producto value, a value the catalog does not know, or an inactive product. */
  unknown_node_key: string;
  /** The product exists and is active but has no active audio - or, when one audio is selected, that audio does not exist, is off or is unavailable. */
  no_audios_node_key: string;
  /** The contact does not carry the gate tag: nothing is sent. */
  gate_closed_node_key: string;
}

/**
 * Versioned-execution only (F06): calls another published flow of the same account and resumes at
 * `next_node_key` of THIS flow when the callee reaches its END. The legacy runner does not support it
 * (it ends the run as unknown_node_type) and the legacy validator rejects it.
 */
export interface ExecuteFlowNodeConfig {
  target_flow_id: string;
  /** Node of THIS flow where the run resumes when the callee finishes normally. */
  next_node_key: string;
  /** P8: a send node of THIS flow whose first send is handed to the callee as its inherited reference message. */
  reference_node_key?: string;
  /** P8: "stop" (default) ends the run, instead of returning, when the customer wrote spontaneously while the callee was waiting. */
  on_customer_reply?: "stop" | "continue";
}

// Terminal nodes carry no config — they just stop the run.
export interface EndNodeConfig {
  /**
   * P8. "run" (default, the historic behaviour): ends the whole execution, whatever flow the run is inside.
   * "subflow": inside a called flow, ends THIS flow and returns to the caller; outside one it ends the run like "run".
   */
  scope?: "run" | "subflow";
}

/**
 * Total union — every concrete node_type the v1 engine understands.
 * Add new node types here and the engine's switch will flag missing
 * cases via TypeScript's exhaustiveness check.
 *
 * v1.5+ additions (collect_input, condition, set_tag, http_fetch) will
 * extend this union — out-of-scope for the v1 engine PR.
 */
export type FlowNodeConfig =
  | { node_type: "start"; config: StartNodeConfig }
  | { node_type: "send_message"; config: SendMessageNodeConfig }
  | { node_type: "send_buttons"; config: SendButtonsNodeConfig }
  | { node_type: "send_list"; config: SendListNodeConfig }
  | { node_type: "send_media"; config: SendMediaNodeConfig }
  | { node_type: "collect_input"; config: CollectInputNodeConfig }
  | { node_type: "condition"; config: ConditionNodeConfig | CompoundConditionNodeConfig }
  | { node_type: "set_tag"; config: SetTagNodeConfig }
  | { node_type: "delay"; config: DelayNodeConfig }
  | { node_type: "set_contact_field"; config: SetContactFieldNodeConfig }
  | { node_type: "handoff"; config: HandoffNodeConfig }
  | { node_type: "end"; config: EndNodeConfig }
  | { node_type: "execute_flow"; config: ExecuteFlowNodeConfig }
  | { node_type: "send_product_audios"; config: SendProductAudiosNodeConfig };

export type FlowNodeType = FlowNodeConfig["node_type"];

// ============================================================
// Triggers (matches `flows.trigger_type` + `trigger_config`)
// ============================================================

export interface KeywordTriggerConfig {
  /** One or more keywords. Match is case-insensitive by default. */
  keywords: string[];
  /**
   * `contains` (default): case-insensitive substring. `exact`: the whole message. `word` (opt-in): whole words, folding case, accents and
   * punctuation, evaluated only after every non-`word` flow (see `pickEntryFlow`).
   */
  match_type?: "exact" | "contains" | "word";
  /** Ignored by `word` (always case-insensitive). */
  case_sensitive?: boolean;
  /**
   * `word` only: breaks a tie between flows whose best keyword has the same number of words (higher wins; default 0). A tie that remains
   * is ambiguous and starts nothing. Non-negative integer.
   */
  word_priority?: number;
  /**
   * TEMPORARY UX metadata (feat/flow-advertising-links) — the message
   * pre-filled by a `wa.me` advertising link. Purely descriptive: the
   * engine's keyword matcher never reads this field, only `keywords`
   * (which the builder keeps in sync with this value — see
   * `syncAdvertisingMessageIntoKeywords` in `@/lib/flows/advertising-link`).
   * Optional; absent on every Flow saved before this feature shipped.
   */
  advertising_message?: string;
}

// No knobs in v1 — the trigger has a single semantic. Kept as a type
// alias (not an empty interface) for forward compat without tripping
// the no-empty-object-type lint rule.
export type FirstInboundTriggerConfig = Record<string, never>;

export type FlowTriggerConfig =
  | { trigger_type: "keyword"; config: KeywordTriggerConfig }
  | { trigger_type: "first_inbound_message"; config: FirstInboundTriggerConfig }
  | { trigger_type: "manual"; config: Record<string, never> };

// ============================================================
// DB-row shapes (read by the engine via supabaseAdmin)
// ============================================================

export interface FlowRow {
  id: string;
  /** Account tenancy (NOT NULL post-017). The engine looks up active
   *  flows for inbound dispatch using this field. */
  account_id: string;
  /** Author. Used as a default sender-of-record on engine sends and
   *  preserved on flow_runs for log/audit display. */
  user_id: string;
  name: string;
  description: string | null;
  status: "draft" | "active" | "archived";
  trigger_type: "keyword" | "first_inbound_message" | "manual";
  trigger_config: KeywordTriggerConfig | FirstInboundTriggerConfig | Record<string, unknown>;
  entry_node_id: string | null;
  fallback_policy: FlowFallbackPolicy;
  execution_count: number;
  last_executed_at: string | null;
  /** Latest immutable snapshot, populated only after an activation. */
  active_version_id?: string | null;
  created_at: string;
  updated_at: string;
}

export interface FlowNodeRow {
  id: string;
  flow_id: string;
  node_key: string;
  node_type: FlowNodeType;
  config: Record<string, unknown>;
  position_x: number;
  position_y: number;
  created_at: string;
}

export interface FlowRunRow {
  id: string;
  flow_id: string;
  /** Tenancy. Matches flows.account_id; NOT NULL post-017. */
  account_id: string;
  /** Audit. Matches the parent flow.user_id. */
  user_id: string;
  contact_id: string | null;
  conversation_id: string | null;
  status:
    | "active"
    | "completed"
    | "handed_off"
    | "timed_out"
    | "paused_by_agent"
    | "failed";
  current_node_key: string | null;
  last_prompt_message_id: string | null;
  vars: Record<string, unknown>;
  reprompt_count: number;
  started_at: string;
  last_advanced_at: string;
  ended_at: string | null;
  end_reason: string | null;
  /** Durable wait (migration 069). NULL unless the run is parked at a durable `delay`. */
  wait_until?: string | null;
  wait_node_key?: string | null;
  wait_claim_token?: string | null;
  wait_claimed_at?: string | null;
  /** Subflow execution (migration 070). NULL = the run is inside its root flow (flow_id); otherwise the flow it is currently inside. */
  current_flow_id?: string | null;
}

// ============================================================
// Fallback policy (matches flows.fallback_policy JSONB)
// ============================================================

export interface FlowFallbackPolicy {
  /** What to do when the customer reply doesn't match any option. */
  on_unknown_reply: "reprompt" | "handoff" | "ignore";
  /** Max reprompts before applying `on_exhaust`. */
  max_reprompts: number;
  /** Stale-run sweep cutoff. */
  on_timeout_hours: number;
  /** What to do once max_reprompts has been hit. */
  on_exhaust: "handoff" | "end";
}

export const DEFAULT_FALLBACK_POLICY: FlowFallbackPolicy = {
  on_unknown_reply: "reprompt",
  max_reprompts: 2,
  on_timeout_hours: 24,
  on_exhaust: "handoff",
};

// ============================================================
// Engine input — what `dispatchInboundToFlows` accepts
// ============================================================

/**
 * Normalised view of an inbound message that the runner needs. The
 * webhook lifts this out of the raw Meta payload before invoking the
 * runner; keeps the runner free of any WhatsApp-API specifics.
 */
export type ParsedInbound =
  | {
      kind: "text";
      /** The user's typed message body. */
      text: string;
      /** Meta's `messages[0].id` — used for idempotency. */
      meta_message_id: string;
    }
  | {
      kind: "interactive_reply";
      /** The reply_id of the tapped button or list row. */
      reply_id: string;
      /** The visible title of the tapped option (for logging). */
      reply_title: string;
      meta_message_id: string;
      /** The wamid of the tapped message (`context.id`). Lets a late tap find the run that asked (late-reply.ts). */
      context_message_id?: string;
    };

export interface DispatchInboundInput {
  /** Account tenancy key. Drives the lookup of active flows and the
   *  idempotency check for previously-seen inbound message_ids. */
  accountId: string;
  /** Sender-of-record for the bot's outbound prompts on engine
   *  sends. Set by the webhook to the WhatsApp config owner. */
  userId: string;
  contactId: string;
  conversationId: string;
  message: ParsedInbound;
  /**
   * Set ONLY by the webhook, for a contact known only by a WhatsApp user id (BSUID): the ids of the flows the database authorizes for that
   * contact (bsuid_flow_scope). Every other flow is treated as absent, and an active run of a flow outside this list is neither advanced
   * nor answered. Undefined (every phone contact) = unchanged behavior.
   */
  restrictToFlowIds?: string[];
  /** What happens after the flows if none uses the message. Only needed when it has to wait its turn (follow-up lanes). */
  downstream?: QueuedDownstream;
  /** A retry of a message seen before: if it already went through the contact's queue it is not handled again. */
  redelivery?: boolean;
}

export interface QueuedDownstream {
  conversationId: string;
  configOwnerUserId: string;
  text: string;
  interactiveReplyId: string | null;
  automations: boolean;
  ai: { suppressWhenAutomationsActive: boolean } | null;
}

export interface DispatchInboundResult {
  /**
   * True iff the runner handled the message — it either advanced an
   * existing run or started a new one matching a flow trigger.
   * Webhook uses this to decide whether to also fire automations.
   */
  consumed: boolean;
  /** For diagnostics / logging — null when not consumed. */
  flow_run_id?: string;
  /** For diagnostics. */
  outcome?:
    | "advanced"
    | "started"
    | "completed"
    | "handed_off"
    | "fallback_fired"
    | "duplicate_inbound_ignored"
    | "waiting"
    /** Follow-up lanes: the message waits for the contact's turn and is handled afterwards. */
    | "queued"
    /** ROS-09A: a destination asked for during a product flow was recorded to be served afterwards. */
    | "destination_deferred"
    | "no_match";
}

// ============================================================
// Helpers — exhaustiveness assertions
// ============================================================

/**
 * Throws a typed compile-time error if the switch over a discriminated
 * union forgets a case. Used in the engine's node-type switch.
 */
export function assertNever(x: never): never {
  throw new Error(`Unhandled node type: ${JSON.stringify(x)}`);
}
