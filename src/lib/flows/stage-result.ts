/**
 * What a stage after the flows (automations, AI reply) can tell the queue. Before this, both swallowed every error and the queue marked the
 * stage done whatever happened.
 *   ok          it ran to its end (it may or may not have sent: the stage itself decides to send).
 *   skipped     it had nothing to do (feature off, contact blocked, a human owns the thread, a pause).
 *   failed_safe it failed BEFORE any effect (a read error, a refused claim): running it again cannot duplicate anything.
 *   uncertain   it failed after an effect may have happened (an automation threw, a reply may have gone out): never run again blindly.
 */
export type StageResult = "ok" | "skipped" | "failed_safe" | "uncertain";

export class StageFailedSafeError extends Error {
  constructor() { super("stage_failed_safe"); this.name = "StageFailedSafeError"; }
}
export class StageUncertainError extends Error {
  constructor() { super("stage_uncertain"); this.name = "StageUncertainError"; }
}
