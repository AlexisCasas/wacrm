/**
 * Loop protection for ONE advance pass of the Flow runner (the stretch between two points where the run waits for the customer or for a timer).
 *
 * A node that auto-advances and is entered twice in the same pass can only be a loop: nothing outside the pass can change between the two visits.
 * Visits are tracked per subflow frame, so calling the same subflow twice in a row is not mistaken for a loop. The step ceiling is a backstop for
 * whatever the frame rule cannot see; it is far above any legitimate sequence and is not the loop detector.
 */
export const MAX_STEPS_PER_PASS = 512;

export type PassVerdict = "ok" | "cycle" | "step_limit";

export function createPassGuard(maxSteps: number = MAX_STEPS_PER_PASS) {
  let steps = 0;
  const frames: Set<string>[] = [new Set()];
  const top = () => frames[frames.length - 1];
  return {
    visit(nodeKey: string): PassVerdict {
      if (++steps > maxSteps) return "step_limit";
      if (top().has(nodeKey)) return "cycle";
      top().add(nodeKey);
      return "ok";
    },
    /** A subflow was entered: its nodes are a new graph, keys may repeat those of the caller. */
    enterSubflow(): void {
      frames.push(new Set());
    },
    /** Back in the caller. A pass that STARTED inside the subflow has no caller record yet, so it opens an empty one. */
    leaveSubflow(): void {
      frames.pop();
      if (frames.length === 0) frames.push(new Set());
    },
  };
}
