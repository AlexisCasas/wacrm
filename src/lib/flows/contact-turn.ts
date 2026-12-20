import { randomUUID } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";

import { mayContinueUnconfirmed } from "./lanes-behaviour";

/**
 * One contact, one walker. `pass-registry` covers this process synchronously; the database lease (migration 20270211000000) extends it
 * to every process. Without the migration, or if the database cannot answer, the turn is NOT proven: an account with follow-up
 * lanes then waits (nothing is sent without the turn), and every other account behaves as before this module, with only the
 * in-process registry.
 */
export interface ContactTurn {
  /** Another walker (this process or another) had the contact when the turn was asked for. */
  busy: boolean;
  /** The database confirmed, on this call, that the turn is ours. */
  proven: boolean;
  /** After `stillMine` answered false: true when it could not be confirmed, false when somebody else has it. */
  unconfirmed: boolean;
  /** Asked before every send. False when somebody else has taken the turn, or, on a lane account, when it cannot be confirmed. */
  stillMine(): Promise<boolean>;
  release(): Promise<void>;
}

interface Entry { count: number; holder: string; held: boolean; timer?: ReturnType<typeof setInterval> }
interface Store { entries: Map<string, Entry>; releasing: Map<string, Promise<unknown>>; missingUntil: number }

const holderOfStore = globalThis as typeof globalThis & { __flowContactTurns?: Store };
const store = () => (holderOfStore.__flowContactTurns ??= { entries: new Map(), releasing: new Map(), missingUntil: 0 });

const leaseSeconds = () => Number(process.env.FLOW_TURN_LEASE_SECONDS) || 90;
const MISSING_CODES = new Set(["PGRST202", "42883"]);
const MISSING_RETRY_MS = 60_000;

async function call(db: SupabaseClient, fn: string, args: Record<string, unknown>): Promise<unknown> {
  try {
    const { data, error } = await db.rpc(fn, args);
    if (!error) return data;
    if (MISSING_CODES.has((error as { code?: string }).code ?? "")) store().missingUntil = Date.now() + MISSING_RETRY_MS;
    else console.error("[flows] contact turn unavailable:", (error as { code?: string }).code ?? "error");
  } catch {
    console.error("[flows] contact turn unavailable: request failed");
  }
  return null;
}

/** `localBusy` is read by the caller from the in-process registry BEFORE claiming it, with no await in between. */
export async function takeContactTurn(db: SupabaseClient, accountId: string, contactId: string, localBusy: boolean): Promise<ContactTurn> {
  const s = store();
  const key = `${accountId}:${contactId}`;
  let entry = s.entries.get(key);
  if (!entry) { entry = { count: 0, holder: randomUUID(), held: false }; s.entries.set(key, entry); }
  const mine = entry;
  mine.count += 1;
  const ids = { p_account: accountId, p_contact: contactId, p_holder: mine.holder };

  let refused = false;
  let proven = false;
  if (Date.now() >= s.missingUntil) {
    await s.releasing.get(key);
    const got = await call(db, "flow_turn_acquire", { ...ids, p_seconds: leaseSeconds() });
    if (got === false) refused = true;
    else if (got === true) {
      proven = true;
      mine.held = true;
      if (!mine.timer) {
        mine.timer = setInterval(() => { void call(db, "flow_turn_renew", { ...ids, p_seconds: leaseSeconds() }); }, (leaseSeconds() * 1000) / 3);
        mine.timer.unref?.();
      }
    }
  }

  let released = false;
  const turn: ContactTurn = {
    busy: localBusy || refused,
    proven,
    unconfirmed: false,
    async stillMine() {
      const renewed = mine.held ? await call(db, "flow_turn_renew", { ...ids, p_seconds: leaseSeconds() }) : null;
      if (renewed === true) return true;
      if (renewed === false) return false;
      if (await mayContinueUnconfirmed(db, accountId)) return true;
      turn.unconfirmed = true;
      return false;
    },
    async release() {
      if (released) return;
      released = true;
      mine.count -= 1;
      if (mine.count > 0) return;
      if (mine.timer) clearInterval(mine.timer);
      s.entries.delete(key);
      if (!mine.held) return;
      const done = call(db, "flow_turn_release", ids);
      s.releasing.set(key, done);
      await done;
      if (s.releasing.get(key) === done) s.releasing.delete(key);
    },
  };
  return turn;
}
