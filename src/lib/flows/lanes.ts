import type { FlowRunRow } from "./types";

/** See docs/flows/followup-lanes-design.md. A row from a database without the column is a main run. */
export type FlowLane = "main" | "follow_up" | "follow_up_pending";
export const LANE_COUNT = 3;

export interface ActiveRuns {
  main: FlowRunRow | null;
  followUp: FlowRunRow | null;
}

export function laneOf(run: FlowRunRow): FlowLane {
  return (run as FlowRunRow & { lane?: FlowLane }).lane ?? "main";
}

/** `runs` newest first. A pending follow-up has not sent anything yet, so it takes no part in replies. */
export function splitByLane(runs: FlowRunRow[]): ActiveRuns {
  return {
    main: runs.find((r) => laneOf(r) === "main") ?? null,
    followUp: runs.find((r) => laneOf(r) === "follow_up") ?? null,
  };
}
