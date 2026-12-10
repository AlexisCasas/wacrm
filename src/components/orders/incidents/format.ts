import type { IncidentWorkState } from "@/lib/orders/incidents/inbox-types";
import type { IncidentPriority, IncidentStatus } from "@/lib/orders/incidents/types";

// Display helpers of the incidents inbox. The three states read differently (colour AND label).
export const STATUS_TONE: Record<IncidentStatus, string> = {
  detected: "bg-amber-500/15 text-amber-700 dark:text-amber-300",
  in_progress: "bg-sky-500/15 text-sky-700 dark:text-sky-300",
  resolved: "bg-emerald-500/15 text-emerald-700 dark:text-emerald-300",
};

export const WORK_STATE_TONE: Record<IncidentWorkState, string> = {
  pending: STATUS_TONE.detected,
  investigating: "bg-violet-500/15 text-violet-700 dark:text-violet-300",
  in_progress: STATUS_TONE.in_progress,
  reopened: "bg-red-500/15 text-red-700 dark:text-red-300",
  resolved: STATUS_TONE.resolved,
  dismissed: "bg-slate-500/15 text-slate-700 dark:text-slate-300",
};

export const PRIORITY_TONE: Record<IncidentPriority, string> = {
  low: "bg-slate-500/15 text-slate-700 dark:text-slate-300",
  medium: "bg-orange-500/15 text-orange-700 dark:text-orange-300",
  high: "bg-red-500/15 text-red-700 dark:text-red-300",
};

/** The first block of the id: the same prefix the search accepts. */
export const shortReference = (id: string) => id.slice(0, 8);

export function limaDateTime(iso: string, locale: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  return new Intl.DateTimeFormat(locale, { timeZone: "America/Lima", day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).format(date);
}
