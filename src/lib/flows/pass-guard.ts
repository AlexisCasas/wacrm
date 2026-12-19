/**
 * Loop protection for ONE advance pass of the Flow runner (the stretch between two points where the run waits for the customer or for a timer).
 *
 * Entering a node twice is not by itself a loop: a flow may set a tag or a field, come back to a condition and leave. What is never allowed is
 *   - executing the SAME sending node twice in one pass (the customer would get the same message again without having done anything), and
 *   - entering any node more than MAX_VISITS_PER_NODE times (a loop that sends nothing and never leaves).
 * "The same node" means the same node of the same flow reached through the same chain of call nodes, so two different `execute_flow` nodes may
 * call one subflow and both send, while a caller that loops back onto its own call node may not.
 *
 * Accepted limits: a loop that is meant to repeat a message within one pass is cut (none can exist without a customer reply or a timer in it);
 * a pass that starts INSIDE a subflow does not know the call node it came from, so a caller loop can repeat that subflow once more. Loops that
 * cross a button, an input or a durable wait are separate passes and are not covered here.
 */
export const MAX_STEPS_PER_PASS = 512;
export const MAX_VISITS_PER_NODE = 8;

export type PassVerdict = "ok" | "repeated_send" | "revisit_limit" | "step_limit";

export function createPassGuard(maxSteps: number = MAX_STEPS_PER_PASS) {
  let steps = 0;
  const callPath: string[] = [];
  const visits = new Map<string, number>();
  return {
    visit(flowId: string, nodeKey: string, sends: boolean): PassVerdict {
      if (++steps > maxSteps) return "step_limit";
      const place = JSON.stringify([callPath, flowId, nodeKey]);
      const times = (visits.get(place) ?? 0) + 1;
      visits.set(place, times);
      if (sends && times > 1) return "repeated_send";
      return times > MAX_VISITS_PER_NODE ? "revisit_limit" : "ok";
    },
    enterSubflow(callNodeKey: string): void {
      callPath.push(callNodeKey);
    },
    leaveSubflow(): void {
      callPath.pop();
    },
  };
}
